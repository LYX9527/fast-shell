import AppKit
import Foundation
import Observation
import SwiftUI

private enum KafkaBrowser: String, CaseIterable {
    case brokers = "节点", topics = "主题", groups = "消费组"

    var operation: String {
        switch self {
        case .brokers: "health"
        case .topics: "topics"
        case .groups: "groups"
        }
    }
    var rowKind: String {
        switch self {
        case .brokers: "broker"
        case .topics: "topic"
        case .groups: "group"
        }
    }
}

private enum KafkaTopicPage: String, CaseIterable {
    case messages = "消息", partitions = "分区", configs = "配置", plot = "图表"
}

private enum KafkaStart: String, CaseIterable {
    case earliest, latest, time, offset

    var title: String {
        switch self {
        case .earliest: "最早"
        case .latest: "最新"
        case .time: "日期时间"
        case .offset: "偏移量"
        }
    }
}

private struct KafkaRecord: Identifiable {
    struct ID: Hashable {
        let partition: Int
        let offset: Int64
    }

    let id: ID
    let timestamp: Date?
    let key: Data?
    let value: Data?
    let headers: String
    var retainedBytes: Int { (key?.count ?? 0) + (value?.count ?? 0) + headers.utf8.count + 128 }

    init?(_ row: KafkaRow) {
        guard row.kind == "record", row.fields.count >= 8,
              let partition = Int(row.text(0)), let offset = Int64(row.text(1)) else { return nil }
        id = .init(partition: partition, offset: offset)
        timestamp = Int64(row.text(2)).flatMap { $0 >= 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
        key = row.text(5) == "true" ? nil : row.fields[3]
        value = row.text(6) == "true" ? nil : row.fields[4]
        headers = row.text(7)
    }

    func matches(_ term: String) -> Bool {
        term.isEmpty || String(id.offset).contains(term) || String(id.partition).contains(term)
            || headers.localizedStandardContains(term)
            || timestamp?.formatted(date: .numeric, time: .standard).localizedStandardContains(term) == true
            || [key, value].contains { bytes in
                bytes.flatMap { String(data: $0, encoding: .utf8) }?.localizedStandardContains(term) == true
            }
    }

    static func schemaID(in bytes: Data?) -> UInt32? {
        guard let bytes, bytes.count >= 5, bytes.first == 0 else { return nil }
        let id = bytes.dropFirst().prefix(4).reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
        return id <= UInt32(Int32.max) ? id : nil
    }
}

private enum KafkaMessageMatch: String, CaseIterable {
    case contains = "包含", equals = "等于", startsWith = "开头是", endsWith = "结尾是"

    func matches(_ text: String, _ pattern: String) -> Bool {
        switch self {
        case .contains: text.contains(pattern)
        case .equals: text == pattern
        case .startsWith: text.hasPrefix(pattern)
        case .endsWith: text.hasSuffix(pattern)
        }
    }
}

private struct KafkaMessageFilter: Equatable {
    var enabled = false
    var mode = KafkaMessageMatch.contains
    var key = ""
    var value = ""

    var active: Bool { enabled && (!key.isEmpty || !value.isEmpty) }

    func matches(_ record: KafkaRecord) -> Bool {
        guard active else { return true }
        func match(_ bytes: Data?, pattern: String) -> Bool {
            guard !pattern.isEmpty else { return true }
            guard let bytes, let text = String(data: bytes, encoding: .utf8) else { return false }
            return mode.matches(text, pattern)
        }
        return match(record.key, pattern: key) && match(record.value, pattern: value)
    }
}

private struct KafkaReceiveSettings: Equatable {
    let partition: String
    let start: KafkaStart
    let position: String
    let max: Int
}

private struct KafkaReceiveProtocolError: LocalizedError {
    var errorDescription: String? { "没有收到有效的 Kafka 分区游标；已保留上次收到的消息。" }
}

private struct KafkaRegistrySchema: Decodable {
    let schema: String
    let schemaType: String?
}

private struct KafkaWrite: Identifiable {
    enum Kind {
        case create, deleteTopic, deleteGroup, publish

        var title: String {
            switch self {
            case .create: "创建主题"
            case .deleteTopic: "删除主题"
            case .deleteGroup: "删除消费组"
            case .publish: "发布消息"
            }
        }
        var destructive: Bool { self == .deleteTopic || self == .deleteGroup }
        var operation: String {
            switch self {
            case .create: "createTopic"
            case .deleteTopic: "deleteTopic"
            case .deleteGroup: "deleteGroup"
            case .publish: "produce"
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let cluster: String
    let endpoint: String
    let target: String
    let context: UUID
    let selection: UUID
    let summary: String
    let arguments: [Data]

    var warning: String {
        switch kind {
        case .deleteTopic: "删除主题将移除其中的数据。"
        case .deleteGroup: "删除消费组将移除该组已提交的偏移量。"
        default: "此操作会写入 Kafka。"
        }
    }
}

@Observable @MainActor
final class KafkaWorkbenchSession {
    private(set) var ready = false
    private var connecting = false
    fileprivate private(set) var issue: String?
    fileprivate private(set) var notice: String?
    fileprivate private(set) var bootstrap = ""
    fileprivate private(set) var registryConfigured = false
    fileprivate private(set) var section = KafkaBrowser.brokers
    fileprivate private(set) var page = KafkaTopicPage.messages
    fileprivate private(set) var clusterID = ""
    fileprivate private(set) var controller = ""
    fileprivate private(set) var entries: [KafkaRow] = []
    fileprivate private(set) var selection: String?
    fileprivate private(set) var partitions: [KafkaRow]?
    fileprivate private(set) var configs: [KafkaRow]?
    fileprivate private(set) var groupDetails: [KafkaRow]?
    fileprivate private(set) var records: [KafkaRecord]?
    // Hold at most one inspected snapshot independently of the bounded receive list.
    fileprivate private(set) var inspectedRecord: KafkaRecord?
    fileprivate var selectedRecord: KafkaRecord.ID? { inspectedRecord?.id }
    fileprivate private(set) var schema: String?
    fileprivate private(set) var schemaRequestedID: UInt32?
    fileprivate private(set) var fetching = false
    fileprivate private(set) var schemaLoading = false
    fileprivate private(set) var listLoading = false
    fileprivate private(set) var detailLoading = false
    fileprivate private(set) var writing = false
    fileprivate private(set) var context = UUID()
    fileprivate private(set) var selectionContext = UUID()
    fileprivate private(set) var batch = UUID()

    @ObservationIgnored private var client: KafkaClient?
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private var schemaTask: Task<Void, Never>?
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var listToken = UUID()
    @ObservationIgnored private var detailToken = UUID()
    @ObservationIgnored private var fetchToken = UUID()
    @ObservationIgnored private var schemaToken = UUID()
    fileprivate private(set) var receiveSettings: KafkaReceiveSettings?
    fileprivate private(set) var hasReceivePosition = false
    @ObservationIgnored private var cursors: [Int: Int64] = [:]

    func connect(_ profile: ServiceProfile, password: String?) async {
        guard !ready, !connecting, !Task.isCancelled else { return }
        connecting = true
        issue = nil
        let context = context
        let connection = profile.kafkaConnection
        let client = KafkaClient(connection: connection, password: password)
        let task = Task { [weak self] in
            do {
                let rows = try await client.request("health")
                guard let self, self.context == context, !Task.isCancelled else { return }
                self.applyHealth(rows)
                self.client = client
                self.bootstrap = connection.bootstrap
                self.registryConfigured = connection.schemaRegistry?.isEmpty == false
                self.ready = true
            } catch {
                guard let self, self.context == context, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
            }
        }
        connectionTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard self.context == context else { return }
        connecting = false
        connectionTask = nil
    }

    func disconnect() {
        context = UUID()
        connectionTask?.cancel(); connectionTask = nil
        listTask?.cancel(); listTask = nil
        writeTask?.cancel(); writeTask = nil
        clearDetail()
        client = nil
        ready = false
        connecting = false
        listLoading = false
        writing = false
        issue = nil
        notice = nil
        bootstrap = ""
        registryConfigured = false
        section = .brokers
        entries = []
        clusterID = ""
        controller = ""
        selection = nil
    }

    fileprivate func show(_ section: KafkaBrowser) {
        guard self.section != section else { return }
        self.section = section
        entries = []
        selection = nil
        issue = nil
        notice = nil
        clearDetail()
        refreshList()
    }

    fileprivate func refresh() {
        issue = nil
        notice = nil
        refreshList()
        reloadDetail()
    }

    private func applyHealth(_ rows: [KafkaRow]) {
        let health = rows.first { $0.kind == "health" }
        clusterID = health?.text(0) ?? ""
        controller = health?.text(1) ?? ""
        entries = rows.filter { $0.kind == "broker" }.sorted { (Int($0.text(0)) ?? -1) < (Int($1.text(0)) ?? -1) }
    }

    private func refreshList() {
        guard let client else { return }
        listTask?.cancel()
        let token = UUID(), context = context, section = section
        listToken = token
        listLoading = true
        listTask = Task { [weak self] in
            do {
                let rows = try await client.request(section.operation)
                guard let self, self.context == context, self.listToken == token, !Task.isCancelled else { return }
                if section == .brokers {
                    self.applyHealth(rows)
                } else {
                    self.entries = rows.filter { $0.kind == section.rowKind }.sorted { $0.text(0) < $1.text(0) }
                }
                if let selection = self.selection, !self.entries.contains(where: { $0.text(0) == selection }) {
                    self.select(nil)
                }
                self.listLoading = false
            } catch {
                guard let self, self.context == context, self.listToken == token, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
                self.listLoading = false
            }
        }
    }

    fileprivate func select(_ name: String?) {
        guard selection != name else { return }
        selection = name
        issue = nil
        notice = nil
        clearDetail()
        reloadDetail()
    }

    fileprivate func showPage(_ page: KafkaTopicPage) {
        guard self.page != page else { return }
        self.page = page
        if page == .configs ? configs == nil : partitions == nil { reloadDetail() }
    }

    private func clearDetail() {
        selectionContext = UUID()
        detailTask?.cancel(); detailTask = nil
        detailLoading = false
        pauseReceive(showNotice: false)
        receiveSettings = nil
        cursors.removeAll()
        hasReceivePosition = false
        clearRecords()
        page = .messages
        partitions = nil
        configs = nil
        groupDetails = nil
    }

    private func reloadDetail() {
        guard let client, let selection, section != .brokers else { return }
        detailTask?.cancel()
        let token = UUID(), context = selectionContext
        let op = section == .groups ? "group" : (page == .configs ? "configs" : "topic")
        detailToken = token
        detailLoading = true
        detailTask = Task { [weak self] in
            do {
                let rows = try await client.request(op, [Data(selection.utf8)])
                guard let self, self.selectionContext == context, self.detailToken == token, !Task.isCancelled else { return }
                switch op {
                case "group": self.groupDetails = rows
                case "configs": self.configs = rows.filter { $0.kind == "config" }.sorted { $0.text(0) < $1.text(0) }
                default:
                    self.partitions = rows.filter { $0.kind == "partition" }
                        .sorted { (Int($0.text(0)) ?? -1) < (Int($1.text(0)) ?? -1) }
                }
                self.detailLoading = false
            } catch {
                guard let self, self.selectionContext == context, self.detailToken == token, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
                self.detailLoading = false
            }
        }
    }

    fileprivate func startReceive(_ settings: KafkaReceiveSettings) {
        guard client != nil, section == .topics, selection != nil, !fetching, (1...500).contains(settings.max) else { return }
        receiveSettings = settings
        cursors.removeAll()
        hasReceivePosition = false
        clearRecords()
        records = []
        resumeReceive()
    }

    fileprivate func resumeReceive() {
        guard let client, section == .topics, let selection, let settings = receiveSettings, !fetching else { return }
        issue = nil
        notice = nil
        fetching = true
        let token = UUID(), context = selectionContext
        fetchToken = token
        let arguments = [selection, settings.partition, settings.start.rawValue, settings.position, String(settings.max)].map { Data($0.utf8) }
        fetchTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    guard let cursor = self?.encodedCursors() else { return }
                    let rows = try await client.request("receive", arguments + [cursor])
                    guard let self, self.selectionContext == context, self.fetchToken == token, !Task.isCancelled else { return }
                    let received = try self.applyReceive(rows, limit: settings.max)
                    try await Task.sleep(for: received == 0 ? .seconds(2) : .milliseconds(750))
                }
            } catch {
                guard let self, self.selectionContext == context, self.fetchToken == token, !Task.isCancelled else { return }
                self.issue = "接收已暂停：\(error.localizedDescription)"
                self.fetching = false
                self.fetchTask = nil
            }
        }
    }

    private func encodedCursors() -> Data {
        Data(cursors.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",").utf8)
    }

    private func applyReceive(_ rows: [KafkaRow], limit: Int) throws -> Int {
        var next: [Int: Int64] = [:]
        var fresh: [KafkaRecord] = []
        for row in rows {
            if row.kind == "cursor", row.fields.count == 2, let partition = Int(row.text(0)), partition >= 0,
               let offset = Int64(row.text(1)), offset >= 0, next.updateValue(offset, forKey: partition) == nil {
                continue
            }
            if let record = KafkaRecord(row) { fresh.append(record); continue }
            throw KafkaReceiveProtocolError()
        }
        guard !next.isEmpty, fresh.allSatisfy({ record in
            next[record.id.partition].map { $0 > record.id.offset } ?? false
        }) else { throw KafkaReceiveProtocolError() }
        cursors = next
        if !hasReceivePosition { hasReceivePosition = true }
        guard !fresh.isEmpty else { return 0 }
        var kept = (records ?? []) + fresh
        var bytes = kept.reduce(0) { $0 + $1.retainedBytes }
        var index = max(0, kept.count - limit)
        bytes -= kept.prefix(index).reduce(0) { $0 + $1.retainedBytes }
        while bytes > 8 * 1_024 * 1_024, index < kept.count {
            bytes -= kept[index].retainedBytes
            index += 1
        }
        if index > 0 { kept.removeFirst(index) }
        records = kept
        return fresh.count
    }

    fileprivate func pauseReceive(showNotice: Bool = true) {
        fetchToken = UUID()
        fetchTask?.cancel(); fetchTask = nil
        if fetching, showNotice { notice = "已暂停接收。继续时从本标签的分区游标读取。" }
        fetching = false
    }

    private func clearRecords() {
        batch = UUID()
        records = nil
        selectRecord(nil)
    }

    fileprivate func selectRecord(_ record: KafkaRecord?) {
        guard selectedRecord != record?.id else { return }
        inspectedRecord = record
        schemaToken = UUID()
        schemaTask?.cancel(); schemaTask = nil
        schemaLoading = false
        schema = nil
        schemaRequestedID = nil
    }

    fileprivate func loadSchema(_ id: UInt32, record: KafkaRecord.ID) {
        guard let client, registryConfigured, selectedRecord == record, !schemaLoading else { return }
        issue = nil
        schema = nil
        schemaRequestedID = id
        schemaLoading = true
        let token = UUID(), batch = batch
        schemaToken = token
        schemaTask = Task { [weak self] in
            do {
                let rows = try await client.request("schema", [Data(String(id).utf8)])
                guard let self, self.batch == batch, self.schemaToken == token, !Task.isCancelled else { return }
                let result = rows.first { $0.kind == "schema" }?.text(0)
                self.schema = result.map { response in
                    let data = Data(response.utf8)
                    if let envelope = try? JSONDecoder().decode(KafkaRegistrySchema.self, from: data) {
                        let contents = KafkaPayload.prettyJSON(Data(envelope.schema.utf8)) ?? envelope.schema
                        return envelope.schemaType.map { "\($0)\n\n\(contents)" } ?? contents
                    }
                    return KafkaPayload.prettyJSON(data) ?? response
                }
                if result == nil { self.issue = "Schema Registry 未返回架构。" }
                self.schemaLoading = false
            } catch {
                guard let self, self.batch == batch, self.schemaToken == token, !Task.isCancelled else { return }
                self.issue = error.localizedDescription
                self.schemaLoading = false
            }
        }
    }

    fileprivate func write(_ request: KafkaWrite) {
        guard let client, !writing, context == request.context, selectionContext == request.selection else { return }
        issue = nil
        notice = nil
        writing = true
        writeTask = Task { [weak self] in
            do {
                let rows = try await client.request(request.kind.operation, request.arguments)
                guard let self, self.context == request.context, !Task.isCancelled else { return }
                self.writing = false
                let sameSelection = self.selectionContext == request.selection
                switch request.kind {
                case .publish:
                    if let row = rows.first(where: { $0.kind == "produced" }) {
                        self.notice = "已发布到 \(request.target)：分区 \(row.text(0))，偏移量 \(row.text(1))。"
                    } else {
                        self.issue = "未收到 \(request.target) 的发布确认。不会自动重试；请先核对主题中的消息。"
                    }
                case .create:
                    self.notice = "已创建主题 \(request.target)。"
                    if self.section == .topics { self.refreshList() }
                case .deleteTopic, .deleteGroup:
                    if sameSelection { self.select(nil) }
                    self.notice = "已\(request.kind.title)：\(request.target)。"
                    if self.section == (request.kind == .deleteTopic ? .topics : .groups) { self.refreshList() }
                }
            } catch {
                guard let self, self.context == request.context, !Task.isCancelled else { return }
                self.writing = false
                self.issue = "\(request.kind.title)未确认（\(request.target)）。不会自动重试；请先核对目标状态。\n\(error.localizedDescription)"
            }
        }
    }
}

private enum KafkaPayload: String, CaseIterable {
    case automatic = "自动", utf8 = "UTF-8", json = "JSON", hex = "Hex", base64 = "Base64"

    static func prettyJSON(_ data: Data) -> String? {
        guard data.count <= 128 * 1_024, let utf8 = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else { return nil }
        // Only change whitespace outside strings: preserve exact number lexemes, member order and duplicate keys.
        let source = Array(utf8.utf8)
        let whitespace: Set<UInt8> = [9, 10, 13, 32]
        var output: [UInt8] = []
        var depth = 0, index = 0
        var quoted = false, escaped = false
        func line() { output.append(10); output.append(contentsOf: repeatElement(32, count: 2 * depth)) }
        while index < source.count {
            guard output.count <= 512 * 1_024, depth <= 128 else { return nil }
            let byte = source[index]
            index += 1
            if quoted {
                output.append(byte)
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
                continue
            }
            switch byte {
            case 34: quoted = true; output.append(byte)
            case 91, 123:
                output.append(byte)
                while index < source.count && whitespace.contains(source[index]) { index += 1 }
                if index < source.count, source[index] == (byte == 91 ? 93 : 125) {
                    output.append(source[index]); index += 1
                } else { depth += 1; line() }
            case 93, 125: depth = max(0, depth - 1); line(); output.append(byte)
            case 44: output.append(byte); line()
            case 58: output.append(contentsOf: [58, 32])
            default: if !whitespace.contains(byte) { output.append(byte) }
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    func string(_ data: Data, preview: Bool = false) -> String? {
        let limit = 16 * 1_024
        let bytes = preview ? Data(data.prefix(limit)) : data
        switch self {
        case .automatic:
            return Self.prettyJSON(data) ?? Self.utf8.string(data, preview: preview) ?? Self.hex.string(data, preview: preview)
        case .utf8:
            if preview, bytes.count < data.count {
                guard String(data: data, encoding: .utf8) != nil else { return nil }
                for drop in 0...3 {
                    if let value = String(data: bytes.dropLast(drop), encoding: .utf8) { return value }
                }
                return nil
            }
            return String(data: bytes, encoding: .utf8)
        case .json: return Self.prettyJSON(data)
        case .hex:
            let digits = Array("0123456789abcdef".utf8)
            var hex: [UInt8] = []
            hex.reserveCapacity(bytes.count * 2)
            for byte in bytes {
                hex.append(digits[Int(byte >> 4)])
                hex.append(digits[Int(byte & 0x0f)])
            }
            return String(decoding: hex, as: UTF8.self)
        case .base64: return bytes.base64EncodedString()
        }
    }
}

private struct KafkaMessageSplit {
    static let initialFraction: CGFloat = 0.44
    static let dividerWidth: CGFloat = 9
    static let minimumListWidth: CGFloat = 248
    static let minimumInspectorWidth: CGFloat = 328
    static let minimumWidth = minimumListWidth + dividerWidth + minimumInspectorWidth

    let width: CGFloat
    var availableWidth: CGFloat { width - Self.dividerWidth }

    func clampedListWidth(_ proposed: CGFloat) -> CGFloat {
        min(max(Self.minimumListWidth, proposed), availableWidth - Self.minimumInspectorWidth)
    }

    func fraction(for proposed: CGFloat) -> CGFloat { clampedListWidth(proposed) / availableWidth }
}

private struct KafkaMessageDividerHandle: NSViewRepresentable {
    let drag: (CGFloat, Bool) -> Void
    let reset: () -> Void

    func makeNSView(context: Context) -> Handle { Handle() }

    func updateNSView(_ view: Handle, context: Context) {
        view.drag = drag
        view.reset = reset
    }

    final class Handle: NSView {
        var drag: ((CGFloat, Bool) -> Void)?
        var reset: (() -> Void)?
        private var initialX: CGFloat?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                initialX = nil
                reset?()
            } else {
                initialX = event.locationInWindow.x
            }
        }

        override func mouseDragged(with event: NSEvent) {
            if let initialX { drag?(event.locationInWindow.x - initialX, false) }
        }

        override func mouseUp(with event: NSEvent) {
            if let initialX { drag?(event.locationInWindow.x - initialX, true) }
            initialX = nil
        }
    }
}

@MainActor
struct KafkaWorkbench: View {
    @EnvironmentObject private var drivers: DatabaseWorkbenchModel
    let session: KafkaWorkbenchSession
    let showDrivers: @MainActor () -> Void
    @State private var browseFilter = ""
    @State private var recordFilter = ""
    @State private var messageFilter = KafkaMessageFilter()
    @State private var showMessageFilter = false
    @State private var partition = ""
    @State private var start = KafkaStart.earliest
    @State private var since = Date()
    @State private var offset = "0"
    @State private var maximum = "100"
    @State private var draft: KafkaWriteDraft?
    @State private var messageListFraction = KafkaMessageSplit.initialFraction
    @State private var messageDividerHovered = false
    @State private var messageDividerDelta: CGFloat = 0

    private static let detailPadding: CGFloat = 12

    private var isMessagePage: Bool {
        session.section == .topics && session.selection != nil && session.page == .messages
    }

    var body: some View {
        VStack(spacing: 0) {
            if !session.ready {
                offline
            } else {
                status
                GeometryReader { geometry in
                    if geometry.size.width >= 725 {
                        HStack(spacing: 0) {
                            browser.frame(width: min(265, max(222, geometry.size.width * 0.28)))
                            Rectangle().fill(PanelPalette.track).frame(width: 1).accessibilityHidden(true)
                            detail(allowMessageSplit: true)
                        }
                    } else {
                        VStack(spacing: 0) {
                            browser.frame(height: min(220, max(114, geometry.size.height * 0.34)))
                            rule
                            detail(allowMessageSplit: false)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(.system(size: 11)).foregroundStyle(PanelPalette.ink)
        .background(PanelPalette.surface)
        .tint(PanelPalette.accent)
        .task { await drivers.refreshKafkaComponents() }
        .onChange(of: session.section) { _, _ in browseFilter = "" }
        .onChange(of: session.selectionContext) { _, _ in
            partition = ""; start = .earliest; since = Date(); offset = "0"; recordFilter = ""
            messageFilter = KafkaMessageFilter()
            showMessageFilter = false
            draft = nil
        }
        .onChange(of: session.batch) { _, _ in recordFilter = "" }
        .onChange(of: partitionChoices.map(\.0)) { _, ids in
            if !ids.contains(partition) { partition = "" }
        }
        .sheet(item: $draft) { draft in
            KafkaWriteSheet(draft: draft, dismiss: { self.draft = nil }) { request in
                self.draft = nil
                session.write(request)
            }
        }
    }

    private var offline: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                heading("Kafka 工作台")
                Text("连接后可浏览节点、主题和消费组。消息读取不加入消费组，也不会提交偏移量。")
                    .foregroundStyle(PanelPalette.muted)
                status
                if drivers.kafkaBusy {
                    Label("正在处理 Kafka 所需组件", systemImage: "ellipsis.circle").foregroundStyle(PanelPalette.warning)
                    WorkbenchActivityLine()
                } else if drivers.kafkaReady {
                    Label("Kafka 驱动已就绪", systemImage: "checkmark.circle").foregroundStyle(PanelPalette.good)
                } else if drivers.kafkaDriver == nil || drivers.runtime == nil {
                    Label("正在检查本机 Kafka 驱动", systemImage: "ellipsis.circle").foregroundStyle(PanelPalette.muted)
                } else if drivers.kafkaDriver == .ready {
                    Label("Kafka 需要共享 Java 运行时", systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.warning)
                } else {
                    Label("Kafka 驱动不可用", systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.warning)
                }
                WorkbenchAction("驱动管理", primary: !drivers.kafkaReady && !drivers.kafkaBusy, compact: true, action: showDrivers)
            }.frame(maxWidth: 600, alignment: .leading).padding(14)
        }
    }

    @ViewBuilder private var status: some View {
        if let issue = session.issue {
            statusLine(issue, symbol: "exclamationmark.circle", color: PanelPalette.error)
        } else if let notice = session.notice {
            statusLine(notice, symbol: "info.circle", color: PanelPalette.accent)
        } else if session.writing {
            statusLine("正在等待 Kafka 确认写入…", symbol: "ellipsis.circle", color: PanelPalette.warning)
        }
    }

    private func statusLine(_ text: String, symbol: String, color: Color) -> some View {
        Label { Text(verbatim: text).textSelection(.enabled) } icon: { Image(systemName: symbol) }
            .foregroundStyle(color).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 7).background(PanelPalette.listing)
    }

    private var browser: some View {
        VStack(spacing: 7) {
            Picker("Kafka 浏览范围", selection: Binding(get: { session.section }, set: { session.show($0) })) {
                ForEach(KafkaBrowser.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            HStack(spacing: 4) {
                WorkbenchField(label: "筛选\(session.section.rawValue)", text: $browseFilter, placeholder: "筛选\(session.section.rawValue)", icon: "magnifyingglass")
                iconButton("arrow.clockwise", "刷新\(session.section.rawValue)", action: session.refresh)
                if session.section == .topics {
                    iconButton("plus", "创建主题") { openDraft(.create) }.disabled(session.writing)
                }
                if session.section != .brokers {
                    iconButton("trash", session.section == .topics ? "删除所选主题" : "删除所选消费组") {
                        openDraft(session.section == .topics ? .deleteTopic : .deleteGroup)
                    }.disabled(session.selection == nil || session.writing || internalTopic)
                }
            }
            if session.listLoading { WorkbenchActivityLine(height: 2).accessibilityLabel("正在加载列表") }
            entryList
        }
        .padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(PanelPalette.listing)
    }

    private var entryList: some View {
        let filter = browseFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = session.entries.filter { row in
            filter.isEmpty || row.text(0).localizedStandardContains(filter) || entrySubtitle(row).localizedStandardContains(filter)
        }
        return ScrollView {
            if rows.isEmpty, !session.listLoading {
                hint(filter.isEmpty ? "没有可显示的\(session.section.rawValue)。" : "没有匹配的\(session.section.rawValue)。").padding(6)
            } else {
                LazyVStack(spacing: 2) {
                    ForEach(rows, id: \.entryID) { row in
                        let name = row.text(0), selected = session.selection == name
                        Button { session.select(selected ? nil : name) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: session.section == .brokers ? "Broker \(name)" : name)
                                    .font(.system(size: 11, weight: selected ? .semibold : .regular, design: .monospaced))
                                    .lineLimit(1).truncationMode(.middle)
                                let subtitle = entrySubtitle(row)
                                if !subtitle.isEmpty {
                                    Text(verbatim: subtitle).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                        }
                        .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: selected ? PanelPalette.selected : .clear))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .help(name)
                    }
                }
            }
        }
    }

    private func entrySubtitle(_ row: KafkaRow) -> String {
        switch session.section {
        case .brokers: "\(row.text(1)):\(row.text(2))"
        case .topics: row.text(1) == "true" ? "内部主题" : ""
        case .groups: row.text(1)
        }
    }

    private var internalTopic: Bool {
        session.section == .topics && session.entries.contains { $0.text(0) == session.selection && $0.text(1) == "true" }
    }

    @ViewBuilder private func detail(allowMessageSplit: Bool) -> some View {
        if isMessagePage, let name = session.selection {
            GeometryReader { geometry in
                if allowMessageSplit,
                   geometry.size.width >= KafkaMessageSplit.minimumWidth + 2 * Self.detailPadding,
                   geometry.size.height >= 320 {
                    VStack(alignment: .leading, spacing: 9) {
                        topicHeader(name)
                        messageToolbar
                        rule
                        messageSplit
                    }.padding(Self.detailPadding)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 9) {
                            topicHeader(name)
                            messageToolbar
                            rule
                            compactMessageResults
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(Self.detailPadding)
                    }
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch session.section {
                    case .brokers: brokerDetails
                    case .topics:
                        if let selection = session.selection { topicDetails(selection) }
                        else { hint("选择主题后，可读取消息并查看分区和配置。") }
                    case .groups:
                        if let selection = session.selection { consumerGroupDetails(selection) }
                        else { hint("选择消费组后，可查看成员和已提交偏移量。") }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(Self.detailPadding)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var brokerDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("集群状态")
            Label("已读取集群元数据", systemImage: "checkmark.circle").foregroundStyle(PanelPalette.good)
            valueLine("集群 ID", session.clusterID)
            valueLine("控制器 ID", session.controller)
            valueLine("引导地址", session.bootstrap)
            valueLine("已发现节点", String(session.entries.count))
            rule
            if let row = session.entries.first(where: { $0.text(0) == session.selection }) {
                heading("Broker \(row.text(0))")
                valueLine("主机", row.text(1))
                valueLine("端口", row.text(2))
                valueLine("机架", row.text(3))
            } else {
                heading("节点")
                dataTable([("ID", 54), ("主机", 165), ("端口", 70), ("机架", 105)], rows: session.entries.map { row in
                    (0..<4).map { row.text($0) }
                })
            }
        }
    }

    private func topicHeader(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline) {
                heading(name).lineLimit(1).truncationMode(.middle).help(name)
                Spacer(minLength: 4)
                if internalTopic {
                    Label("内部主题", systemImage: "lock").foregroundStyle(PanelPalette.muted)
                } else {
                    WorkbenchAction("发布消息…", compact: true) { openDraft(.publish) }.disabled(session.writing)
                }
            }
            Picker("主题详情", selection: Binding(get: { session.page }, set: { session.showPage($0) })) {
                ForEach(KafkaTopicPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            if session.detailLoading { WorkbenchActivityLine(height: 2) }
        }
    }

    private func topicDetails(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            topicHeader(name)
            switch session.page {
            case .messages: EmptyView() // The message page lays out and scrolls its own content.
            case .partitions: partitionDetails
            case .configs: configDetails
            case .plot: plot
            }
        }
    }

    private var partitionChoices: [(String, String)] {
        [("", "所有分区")] + (session.partitions ?? []).map { ($0.text(0), "分区 \($0.text(0))") }
    }

    private var requestLimit: Int? {
        guard let count = Int(maximum.trimmingCharacters(in: .whitespaces)), (1...500).contains(count) else { return nil }
        return count
    }

    private var requestPosition: String? {
        switch start {
        case .earliest, .latest: return ""
        case .time: return String(Int64(since.timeIntervalSince1970 / 60) * 60_000)
        case .offset:
            guard let number = Int64(offset.trimmingCharacters(in: .whitespaces)), number >= 0 else { return nil }
            return String(number)
        }
    }

    private var messageToolbar: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .bottom, spacing: 6) { fetchFields; receiveControls }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .bottom, spacing: 6) { partitionInput; startInput; countInput }
                    receiveControls
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if start == .time {
                HStack(spacing: 5) {
                    DatePicker("起始日期时间", selection: $since, in: Date(timeIntervalSince1970: 0)...Date.distantFuture,
                               displayedComponents: [.date, .hourAndMinute]).controlSize(.small).disabled(session.fetching)
                    hint(TimeZone.current.abbreviation(for: since) ?? "本地时间")
                }
            }
            if start == .offset {
                WorkbenchField(label: "起始偏移量", text: $offset, placeholder: "非负偏移量")
                    .frame(maxWidth: 182).disabled(session.fetching)
            }
            hint(fetchHint)
            if session.fetching {
                Label(session.hasReceivePosition ? "正在接收新消息" : "正在定位起点",
                      systemImage: "dot.radiowaves.left.and.right").foregroundStyle(PanelPalette.good)
            } else if session.receiveSettings != nil {
                Label("已暂停", systemImage: "pause.circle").foregroundStyle(PanelPalette.warning)
            }
        }
    }

    private var fetchHint: String {
        if requestLimit == nil { return "消息保留上限为 1–500 条。" }
        if requestPosition == nil { return "请输入有效的非负偏移量。" }
        if start == .latest { return "从各分区当前末尾开始，只接收之后的新消息；不提交偏移量。" }
        if start == .offset && partition.isEmpty { return "每个分区从同一偏移量起接收；不提交偏移量。" }
        return "只在当前标签保留最近 \(requestLimit ?? 0) 条（最多 8 MiB），不加入消费组或提交偏移量。"
    }

    @ViewBuilder private var fetchFields: some View { partitionInput; startInput; countInput }

    private var partitionInput: some View {
        VStack(alignment: .leading, spacing: 4) {
            hint("分区")
            WorkbenchDropdown("读取分区", selection: $partition, choices: partitionChoices)
        }.frame(idealWidth: 108).disabled(session.fetching)
    }

    private var startInput: some View {
        VStack(alignment: .leading, spacing: 4) {
            hint("起点")
            WorkbenchDropdown("读取起点", selection: $start, choices: KafkaStart.allCases.map { ($0, $0.title) })
        }.frame(idealWidth: 103).disabled(session.fetching)
    }

    private var countInput: some View {
        VStack(alignment: .leading, spacing: 4) {
            hint("保留上限")
            WorkbenchField(label: "保留上限 1–500 条", text: $maximum, placeholder: "100")
        }.frame(width: 72).disabled(session.fetching)
    }

    private var receiveControls: some View {
        let settings = requestLimit.flatMap { count in
            requestPosition.map { KafkaReceiveSettings(partition: partition, start: start, position: $0, max: count) }
        }
        let canResume = session.receiveSettings != nil && session.receiveSettings == settings
        return HStack(spacing: 5) {
            WorkbenchAction(canResume ? "继续接收" : "开始接收", primary: true, compact: true) {
                if canResume { session.resumeReceive() }
                else if let settings { session.startReceive(settings) }
            }.disabled(session.fetching || settings == nil)
            WorkbenchAction("暂停", compact: true) { session.pauseReceive() }.disabled(!session.fetching || !session.hasReceivePosition)
            if canResume {
                WorkbenchAction("从起点重读", compact: true) {
                    if let settings { session.startReceive(settings) }
                }.disabled(session.fetching)
                .help("清除当前列表，按选定起点重新接收。")
            }
            filterButton
        }
    }

    private var filterButton: some View {
        WorkbenchAction(messageFilter.active ? "筛选已启用" : "筛选", compact: true) { showMessageFilter.toggle() }
            .popover(isPresented: $showMessageFilter, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 9) {
                    heading("筛选消息")
                    Toggle("启用键 / 值筛选", isOn: $messageFilter.enabled)
                    WorkbenchDropdown("匹配方式", selection: $messageFilter.mode,
                                      choices: KafkaMessageMatch.allCases.map { ($0, $0.rawValue) })
                    WorkbenchField(label: "匹配键", text: $messageFilter.key, placeholder: "键（可选）")
                    WorkbenchField(label: "匹配值", text: $messageFilter.value, placeholder: "值（可选）")
                    hint("仅筛选本标签已接收的 UTF-8 消息，区分大小写。填写两项时需同时匹配。")
                    HStack {
                        WorkbenchAction("清除", compact: true) { messageFilter = KafkaMessageFilter() }
                        Spacer()
                        WorkbenchAction("完成", primary: true, compact: true) { showMessageFilter = false }
                    }
                }.padding(12).frame(width: 280)
                    .font(.system(size: 11)).foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
            }
    }

    private struct MessageResults {
        let records: [KafkaRecord]
        let matches: [KafkaRecord]
        let filtering: Bool
    }

    private var messageResults: MessageResults {
        let records = session.records ?? []
        let term = recordFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = !term.isEmpty || messageFilter.active
        return MessageResults(records: records,
                              matches: filtering ? records.filter { messageFilter.matches($0) && $0.matches(term) } : records,
                              filtering: filtering)
    }

    private var messageSplit: some View {
        let results = messageResults
        return GeometryReader { geometry in
            let split = KafkaMessageSplit(width: geometry.size.width)
            let startingWidth = split.clampedListWidth(split.availableWidth * messageListFraction)
            let leftWidth = split.clampedListWidth(startingWidth + messageDividerDelta)
            HStack(spacing: 0) {
                messageListPane(results, expanded: true)
                    .padding(.trailing, 8).frame(width: leftWidth)
                    .frame(maxHeight: .infinity, alignment: .topLeading).clipped()
                messageDivider(split, leftWidth: leftWidth)
                ScrollView {
                    messageInspector(results, valuePreviewHeight: max(244, geometry.size.height - 158))
                        .padding(.leading, 8).padding(.bottom, 4)
                }.frame(width: split.availableWidth - leftWidth)
                    .frame(maxHeight: .infinity, alignment: .topLeading).clipped()
            }
        }
    }

    private func messageDivider(_ split: KafkaMessageSplit, leftWidth: CGFloat) -> some View {
        let active = messageDividerHovered || messageDividerDelta != 0
        return Rectangle().fill(PanelPalette.surface)
            .overlay { Rectangle().fill(active ? PanelPalette.accent : PanelPalette.track).frame(width: active ? 2 : 1) }
            .frame(width: KafkaMessageSplit.dividerWidth).frame(maxHeight: .infinity)
            .overlay {
                KafkaMessageDividerHandle(drag: { delta, ended in
                    if ended {
                        if delta != 0 {
                            let startingWidth = split.clampedListWidth(split.availableWidth * messageListFraction)
                            messageListFraction = split.fraction(for: startingWidth + delta)
                        }
                        messageDividerDelta = 0
                    } else {
                        messageDividerDelta = delta
                    }
                }, reset: {
                    messageDividerDelta = 0
                    messageListFraction = KafkaMessageSplit.initialFraction
                })
            }
            .onHover { messageDividerHovered = $0 }
            .onDisappear {
                messageDividerHovered = false
                messageDividerDelta = 0
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("消息列表和详情分隔线")
            .accessibilityValue("列表 \(Double(leftWidth / split.availableWidth).formatted(.percent.precision(.fractionLength(0))))")
            .accessibilityHint("可调整左右栏宽度，连按两次恢复默认宽度")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: messageListFraction = split.fraction(for: leftWidth + split.availableWidth * 0.10)
                case .decrement: messageListFraction = split.fraction(for: leftWidth - split.availableWidth * 0.10)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text("恢复默认宽度")) { messageListFraction = KafkaMessageSplit.initialFraction }
    }

    private var compactMessageResults: some View {
        let results = messageResults
        return VStack(alignment: .leading, spacing: 10) {
            messageListPane(results, expanded: false)
            rule
            messageInspector(results, valuePreviewHeight: 244)
        }
    }

    private func messageListPane(_ results: MessageResults, expanded: Bool) -> some View {
        let records = results.records, matches = results.matches
        return VStack(alignment: .leading, spacing: 7) {
            heading("消息列表")
            WorkbenchField(label: "筛选已读取的消息", text: $recordFilter,
                           placeholder: "筛选偏移量、键、值或消息头", icon: "magnifyingglass")
            hint(results.filtering ? "匹配 \(matches.count) / \(records.count) 条" : "当前保留 \(records.count) 条")
            if !matches.isEmpty {
                if expanded { recordList(matches).frame(maxHeight: .infinity) }
                else { recordList(matches).frame(height: min(194, CGFloat(matches.count) * 27 + 8)) }
            } else if records.isEmpty {
                hint(session.receiveSettings == nil ? "选择起点后，点击「开始接收」。" : "尚未收到消息。")
            } else {
                hint("没有匹配消息。清除筛选条件可查看当前保留的消息。")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func messageInspector(_ results: MessageResults, valuePreviewHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                heading("消息详情")
                Spacer(minLength: 4)
                if session.inspectedRecord != nil {
                    WorkbenchAction("关闭详情", compact: true) { session.selectRecord(nil) }
                }
            }
            if let selected = session.inspectedRecord {
                if !results.records.contains(where: { $0.id == selected.id }) {
                    hint("这条消息已滚出列表，详情仍保留。")
                } else if results.filtering && !results.matches.contains(where: { $0.id == selected.id }) {
                    hint("当前筛选隐藏了这条消息，详情仍保留。")
                }
                KafkaRecordInspector(session: session, record: selected, valuePreviewHeight: valuePreviewHeight).id(selected.id)
            } else {
                hint("从消息列表选择一条记录，即可查看键、值和消息头。")
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recordList(_ records: [KafkaRecord]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(records) { record in
                    let selected = record.id == session.selectedRecord
                    Button { session.selectRecord(record) } label: {
                        HStack(spacing: 9) {
                            Text("P\(record.id.partition) / \(record.id.offset)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced)).lineLimit(1)
                            Text(verbatim: preview(record.key ?? record.value)).lineLimit(1).foregroundStyle(PanelPalette.muted)
                            Spacer(minLength: 0)
                            Text(verbatim: record.timestamp?.formatted(date: .omitted, time: .standard) ?? "—")
                                .foregroundStyle(PanelPalette.muted).monospacedDigit().lineLimit(1)
                        }.padding(.horizontal, 7).frame(minHeight: 25).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(WorkbenchButton(ink: PanelPalette.ink, fill: selected ? PanelPalette.selected : .clear))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityHint("查看分区 \(record.id.partition)、偏移量 \(record.id.offset) 的消息")
                }
            }.padding(4)
        }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
    }

    private func preview(_ data: Data?) -> String {
        guard let data else { return "null" }
        if data.isEmpty { return "空数据" }
        let prefix = data.prefix(100)
        for drop in 0...min(3, prefix.count - 1) {
            if let text = String(data: prefix.dropLast(drop), encoding: .utf8) {
                return text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
                    + (prefix.count < data.count ? "…" : "")
            }
            if prefix.count == data.count { break }
        }
        return "二进制，\(data.count) 字节"
    }

    @ViewBuilder private var partitionDetails: some View {
        if let rows = session.partitions {
            hint("末尾偏移量是下一条消息的位置；与起始偏移量的差值不等于消息数。")
            dataTable([("分区", 48), ("Leader", 60), ("副本", 90), ("ISR", 80), ("起始偏移量", 105), ("末尾偏移量", 105)],
                      rows: rows.map { row in (0..<6).map { row.text($0) } })
        } else if !session.detailLoading { hint("未加载分区。可使用刷新按钮重试。") }
    }

    @ViewBuilder private var configDetails: some View {
        if let rows = session.configs {
            dataTable([("名称", 225), ("值", 180), ("来源", 145)], rows: rows.map { row in
                [row.text(0), row.text(3) == "true" ? "已隐藏（敏感）" : row.text(1), row.text(2)]
            })
        } else if !session.detailLoading { hint("未加载配置。可使用刷新按钮重试。") }
    }

    @ViewBuilder private func consumerGroupDetails(_ name: String) -> some View {
        heading(name)
        if let state = session.entries.first(where: { $0.text(0) == name })?.text(1), !state.isEmpty {
            Label { Text(verbatim: state) } icon: { Image(systemName: "person.2") }.foregroundStyle(PanelPalette.muted)
        }
        if session.detailLoading { WorkbenchActivityLine(height: 2) }
        if let rows = session.groupDetails {
            heading("已提交偏移量")
            dataTable([("主题", 175), ("分区", 48), ("已提交", 82), ("末尾", 82), ("Lag", 82)],
                      rows: rows.filter { $0.kind == "offset" }.map { row in (0..<5).map { row.text($0) } })
            hint("Lag 为末尾与已提交偏移量的差值；未知值显示为破折号。")
            rule
            let members = rows.filter { $0.kind == "member" }
            heading("活跃成员（\(members.count)）")
            dataTable([("成员 ID", 200), ("客户端 ID", 145), ("主机", 99), ("分配分区", 160)],
                      rows: members.map { row in (0..<4).map { row.text($0) } })
        } else if !session.detailLoading { hint("未加载消费组详情。可使用刷新按钮重试。") }
    }

    @ViewBuilder private var plot: some View {
        heading("当前消息分布")
        if let records = session.records, !records.isEmpty {
            let counts = Dictionary(grouping: records, by: { $0.id.partition }).mapValues(\.count)
            let largest = max(1, counts.values.max() ?? 1)
            hint("按分区统计当前保留的 \(records.count) 条消息；不是主题的全部消息。")
            VStack(spacing: 0) {
                ForEach(counts.keys.sorted(), id: \.self) { partition in
                    let count = counts[partition, default: 0]
                    HStack(spacing: 10) {
                        Text("分区 \(partition)").frame(width: 59, alignment: .leading)
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 3).fill(PanelPalette.track)
                                .overlay(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 3).fill(PanelPalette.accent)
                                        .frame(width: geometry.size.width * CGFloat(count) / CGFloat(largest))
                                }
                        }.frame(height: 6).accessibilityHidden(true)
                        Text("\(count) 条").frame(width: 45, alignment: .trailing)
                    }
                    .font(.system(size: 11, design: .monospaced)).padding(.horizontal, 9).frame(minHeight: 27)
                    .accessibilityElement(children: .combine).help("分区 \(partition)：当前保留 \(count) 条消息")
                }
            }.background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
        } else {
            hint("在消息页开始接收后，即可查看按分区统计的消息数。")
        }
    }

    private func valueLine(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name).foregroundStyle(PanelPalette.muted).frame(width: 72, alignment: .leading)
            Text(verbatim: value.isEmpty ? "—" : value).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
        }
    }

    @ViewBuilder private func dataTable(_ headers: [(String, CGFloat)], rows: [[String]]) -> some View {
        if rows.isEmpty { hint("没有数据。") }
        else {
            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 9) {
                        ForEach(headers.indices, id: \.self) { index in
                            Text(headers[index].0).frame(width: headers[index].1, alignment: .leading)
                                .fontWeight(.semibold).foregroundStyle(PanelPalette.muted)
                        }
                    }.padding(7)
                    rule
                    ForEach(rows.indices, id: \.self) { index in
                        HStack(alignment: .top, spacing: 9) {
                            ForEach(headers.indices, id: \.self) { column in
                                let value = rows[index][column]
                                Text(verbatim: value.isEmpty ? "—" : value)
                                    .font(.system(size: 11, design: .monospaced)).lineLimit(2)
                                    .frame(width: headers[column].1, alignment: .leading)
                                    .help(value).textSelection(.enabled)
                            }
                        }.padding(7)
                        if index != rows.count - 1 { rule }
                    }
                }.fixedSize(horizontal: true, vertical: false)
            }
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private func openDraft(_ kind: KafkaWrite.Kind) {
        guard session.ready, !session.writing, kind == .create || session.selection != nil else { return }
        draft = KafkaWriteDraft(kind: kind, cluster: session.clusterID, endpoint: session.bootstrap, name: session.selection ?? "",
                                context: session.context, selection: session.selectionContext, partitions: partitionChoices)
    }

    private func iconButton(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).frame(width: 24, height: 24)
        }.buttonStyle(WorkbenchButton(ink: PanelPalette.accent)).help(title).accessibilityLabel(title)
    }
}

private extension KafkaRow {
    var entryID: String { text(0) }
}

private var rule: some View {
    Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
}

private func heading(_ text: String) -> some View {
    Text(verbatim: text).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
}

private func hint(_ text: String) -> some View {
    Text(verbatim: text).foregroundStyle(PanelPalette.muted).fixedSize(horizontal: false, vertical: true)
}

@MainActor
private struct KafkaRecordInspector: View {
    let session: KafkaWorkbenchSession
    let record: KafkaRecord
    let valuePreviewHeight: CGFloat
    @State private var keyFormat = KafkaPayload.automatic
    @State private var valueFormat = KafkaPayload.automatic
    @State private var copyNote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("分区 \(record.id.partition) / 偏移量 \(record.id.offset)")
                .monospacedDigit()
            hint("时间：\(record.timestamp?.formatted(date: .numeric, time: .standard) ?? "未知")")
            payload("键", bytes: record.key, format: $keyFormat, maxPreviewHeight: 142)
            payload("值", bytes: record.value, format: $valueFormat, maxPreviewHeight: valuePreviewHeight)
            if let copyNote {
                Label(copyNote, systemImage: "info.circle").foregroundStyle(PanelPalette.accent)
            }
            heading("消息头")
            if record.headers.isEmpty { hint("没有消息头。") }
            else { block(record.headers, height: 119) }
            schemaInspector
        }
    }

    private func payload(_ name: String, bytes: Data?, format: Binding<KafkaPayload>, maxPreviewHeight: CGFloat) -> some View {
        let selectedFormat = format.wrappedValue
        let json = (selectedFormat == .automatic || selectedFormat == .json) ? bytes.flatMap(KafkaPayload.prettyJSON) : nil
        let resolved: KafkaPayload
        if selectedFormat == .automatic {
            if json != nil { resolved = .json }
            else if let bytes, String(data: bytes, encoding: .utf8) == nil { resolved = .hex }
            else { resolved = .utf8 }
        } else { resolved = selectedFormat }
        let preview = resolved == .json ? json : bytes.flatMap { resolved.string($0, preview: true) }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                heading(name)
                hint(bytes.map { "\($0.count) 字节" } ?? "null")
                if bytes != nil && selectedFormat == .automatic { hint(resolved.rawValue) }
                Spacer(minLength: 0)
                if let bytes {
                    WorkbenchDropdown("\(name)的显示格式", selection: format, choices: KafkaPayload.allCases.map { ($0, $0.rawValue) })
                        .frame(width: 83)
                    WorkbenchAction("复制\(name)", compact: true) {
                        guard let string = resolved == .json ? json : resolved.string(bytes) else { return }
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        let copied = pasteboard.setString(string, forType: .string)
                        copyNote = copied ? "已复制\(name)（\(resolved.rawValue)）。" : "无法写入剪贴板。"
                    }.disabled(preview == nil)
                }
            }
            if let bytes {
                if let preview {
                    if resolved == .json { jsonBlock(preview, height: maxPreviewHeight) }
                    else { block(preview.isEmpty ? "（空数据）" : preview, height: maxPreviewHeight) }
                    if resolved != .json, bytes.count > 16 * 1_024 {
                        hint("仅预览前 16 KiB；复制时使用所选格式的完整内容。")
                    }
                } else {
                    hint(selectedFormat == .json && bytes.count > 128 * 1_024
                         ? "超过 128 KiB 的内容不进行 JSON 格式化。可切换到 UTF-8、Hex 或 Base64。"
                         : "无法按 \(selectedFormat.rawValue) 显示；可切换到 Hex 或 Base64。")
                }
            }
        }
    }

    @ViewBuilder private var schemaInspector: some View {
        let key = KafkaRecord.schemaID(in: record.key), value = KafkaRecord.schemaID(in: record.value)
        if key != nil || value != nil {
            rule
            heading("Schema Registry")
            hint("Confluent 前缀中的 ID 仅为候选；查询只会发送 ID，不会发送消息内容。")
            if !session.registryConfigured { hint("在连接配置中单独设置 Schema Registry URL 后，才能查询。") }
            HStack(spacing: 7) {
                if let key {
                    schemaButton(key, caption: value == key ? "查询键和值" : "查询键")
                }
                if let value, value != key { schemaButton(value, caption: "查询值") }
            }
            if session.schemaLoading { WorkbenchActivityLine(height: 2) }
            if let schema = session.schema, let id = session.schemaRequestedID {
                hint("架构 ID \(id)（未对键或值进行反序列化）")
                block(schema, height: 190)
            }
        }
    }

    private func schemaButton(_ id: UInt32, caption: String) -> some View {
        WorkbenchAction("\(caption) #\(id)", compact: true) { session.loadSchema(id, record: record.id) }
            .disabled(!session.registryConfigured || session.schemaLoading)
    }

    private static let jsonToken = try? NSRegularExpression(
        pattern: #""(?:\\.|[^"\\])*"|\b(?:true|false|null)\b|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?"#)

    private func jsonLine(_ line: String) -> AttributedString {
        var result = AttributedString()
        var end = line.startIndex
        for match in Self.jsonToken?.matches(in: line, range: NSRange(line.startIndex..., in: line)) ?? [] {
            guard let range = Range(match.range, in: line) else { continue }
            result += AttributedString(String(line[end..<range.lowerBound]))
            var token = AttributedString(String(line[range]))
            if line[range].first == "\"" {
                token.foregroundColor = line[range.upperBound...].first == ":" ? PanelPalette.accent : PanelPalette.good
            } else {
                token.foregroundColor = PanelPalette.warning
            }
            result += token
            end = range.upperBound
        }
        result += AttributedString(String(line[end...]))
        return result
    }

    private func jsonBlock(_ text: String, height: CGFloat) -> some View {
        let lines = text.split(separator: "\n", maxSplits: 2_000, omittingEmptySubsequences: false)
        return VStack(alignment: .leading, spacing: 4) {
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<min(lines.count, 2_000), id: \.self) { index in
                        HStack(spacing: 10) {
                            Text("\(index + 1)").foregroundStyle(PanelPalette.muted)
                                .frame(width: 32, alignment: .trailing).accessibilityHidden(true)
                            Text(jsonLine(String(lines[index]))).fixedSize(horizontal: true, vertical: false)
                                .textSelection(.enabled)
                        }.frame(height: 16, alignment: .leading)
                    }
                }.padding(.vertical, 6).padding(.trailing, 8)
            }.font(.system(size: 11, design: .monospaced))
                .frame(height: min(height, 12 + CGFloat(lines.count) * 16))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
            if lines.count > 2_000 { hint("仅显示前 2,000 行；可复制完整的格式化 JSON。") }
        }
    }

    private func block(_ text: String, height: CGFloat) -> some View {
        ScrollView {
            Text(verbatim: text).font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(7)
        }.frame(height: min(height, max(36, CGFloat(text.prefix(800).filter { $0 == "\n" }.count) * 15 + (text.count > 120 ? 94 : 36))))
            .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
    }
}

private struct KafkaWriteDraft: Identifiable {
    let id = UUID()
    let kind: KafkaWrite.Kind
    let cluster: String
    let endpoint: String
    let name: String
    let context: UUID
    let selection: UUID
    let partitions: [(String, String)]
}

@MainActor
private struct KafkaWriteSheet: View {
    let draft: KafkaWriteDraft
    let dismiss: () -> Void
    let submit: (KafkaWrite) -> Void
    @State private var name = ""
    @State private var partitions = "1"
    @State private var replicas = "1"
    @State private var partition = ""
    @State private var keyNull = true
    @State private var key = ""
    @State private var keyEncoding = KafkaInputEncoding.utf8
    @State private var valueNull = false
    @State private var value = ""
    @State private var valueEncoding = KafkaInputEncoding.utf8
    @State private var pending: KafkaWrite?
    @State private var validation: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading(draft.kind.title)
            if let pending {
                confirmation(pending)
            } else if draft.kind.destructive {
                confirmation(makeWrite(target: draft.name, summary: draft.kind == .deleteTopic ? "目标主题" : "目标消费组",
                                       arguments: [Data(draft.name.utf8)]))
            } else {
                hint("目标集群：\(draft.cluster.isEmpty ? draft.endpoint : draft.cluster)")
                if draft.kind == .create { createForm }
                else { publishForm }
                if let validation {
                    Label(validation, systemImage: "exclamationmark.circle").foregroundStyle(PanelPalette.error)
                }
                HStack {
                    Spacer()
                    WorkbenchAction("取消", compact: true, shortcut: .cancelAction) { dismiss() }
                    WorkbenchAction("核对目标…", primary: true, compact: true, action: prepare)
                }
            }
        }
        .padding(16).frame(width: 460, alignment: .leading).font(.system(size: 11))
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface).tint(PanelPalette.accent)
    }

    private var createForm: some View {
        VStack(alignment: .leading, spacing: 7) {
            hint("主题名称")
            WorkbenchField(label: "新主题名称", text: $name, placeholder: "例如 app.events", autofocus: true)
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    hint("分区数")
                    WorkbenchField(label: "分区数", text: $partitions, placeholder: "1")
                }
                VStack(alignment: .leading, spacing: 4) {
                    hint("副本因子")
                    WorkbenchField(label: "副本因子", text: $replicas, placeholder: "1")
                }
            }
        }
    }

    private var publishForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "主题：\(draft.name)").font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            WorkbenchDropdown("发布分区", selection: $partition,
                              choices: [("", "由生产者选择分区")] + draft.partitions.filter { !$0.0.isEmpty })
                .frame(maxWidth: 200)
            input("键", null: $keyNull, text: $key, format: $keyEncoding)
            input("值", null: $valueNull, text: $value, format: $valueEncoding)
            hint("null 不等于零字节。向压缩主题发布带键的 null 值可能写入墓碑消息。")
        }
    }

    private func input(_ label: String, null: Binding<Bool>, text: Binding<String>, format: Binding<KafkaInputEncoding>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                heading(label)
                Toggle("\(label)为 null", isOn: null).toggleStyle(.checkbox)
                Spacer()
                if !null.wrappedValue {
                    WorkbenchDropdown("\(label)的输入格式", selection: format,
                                      choices: KafkaInputEncoding.allCases.map { ($0, $0.rawValue) }).frame(width: 100)
                }
            }
            if !null.wrappedValue {
                TextEditor(text: text).font(.system(size: 11, design: .monospaced)).scrollContentBackground(.hidden)
                    .padding(4).frame(height: 72).background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 4))
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(PanelPalette.track) }
                    .accessibilityLabel("消息\(label)")
            }
        }
    }

    private func confirmation(_ request: KafkaWrite) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("核对写入目标", systemImage: "exclamationmark.triangle").foregroundStyle(PanelPalette.warning)
            Text(verbatim: "\(request.summary)：\(request.target)").font(.system(size: 11, weight: .medium, design: .monospaced))
                .textSelection(.enabled)
            if !request.cluster.isEmpty { hint("集群 ID：\(request.cluster)") }
            hint("引导地址：\(request.endpoint)")
            hint("\(request.warning) 不会自动重试。")
            HStack {
                if !draft.kind.destructive {
                    WorkbenchAction("返回编辑", compact: true) { pending = nil }
                }
                Spacer()
                WorkbenchAction("取消", compact: true, shortcut: .cancelAction) { dismiss() }
                if draft.kind.destructive {
                    Button("确认\(request.kind.title)", role: .destructive) { submit(request) }
                        .buttonStyle(.bordered).controlSize(.small)
                } else {
                    WorkbenchAction("确认\(request.kind.title)", primary: true, compact: true) { submit(request) }
                }
            }
        }
    }

    private func prepare() {
        validation = nil
        switch draft.kind {
        case .create:
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...249).contains(name.utf8.count), name != ".", name != "..",
                  name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }) else {
                validation = "请输入 1–249 个 ASCII 字母、数字、点、短横线或下划线。名称不能为 . 或 ..。"
                return
            }
            guard let partitionCount = Int32(partitions), partitionCount > 0,
                  let replicaCount = Int16(replicas), replicaCount > 0 else {
                validation = "分区数和副本因子必须是有效的正整数。"
                return
            }
            pending = makeWrite(target: name, summary: "\(partitionCount) 个分区，副本因子 \(replicaCount)；目标主题",
                                arguments: [name, String(partitionCount), String(replicaCount)].map { Data($0.utf8) })
        case .publish:
            guard let keyBytes = keyNull ? Data() : keyEncoding.bytes(key),
                  let valueBytes = valueNull ? Data() : valueEncoding.bytes(value) else {
                validation = "键或值不是有效的所选编码。Hex 必须包含完整字节，Base64 必须有效。"
                return
            }
            let limit = 256 * 1_024
            guard keyBytes.count + valueBytes.count <= limit else {
                validation = "键和值合计最多 256 KiB。"
                return
            }
            let partitionDescription = partition.isEmpty ? "由生产者选择分区" : "分区 \(partition)"
            let keySize = keyNull ? "null" : "\(keyBytes.count) 字节"
            let valueSize = valueNull ? "null" : "\(valueBytes.count) 字节"
            pending = makeWrite(target: draft.name,
                                summary: "\(partitionDescription)，键 \(keySize)，值 \(valueSize)；目标主题",
                                arguments: [draft.name, partition, String(keyNull), String(valueNull)].map { Data($0.utf8) }
                                    + [keyBytes, valueBytes])
        case .deleteTopic, .deleteGroup: break
        }
    }

    private func makeWrite(target: String, summary: String, arguments: [Data]) -> KafkaWrite {
        .init(kind: draft.kind, cluster: draft.cluster, endpoint: draft.endpoint, target: target,
              context: draft.context, selection: draft.selection, summary: summary, arguments: arguments)
    }
}

private enum KafkaInputEncoding: String, CaseIterable {
    case utf8 = "UTF-8", hex = "Hex", base64 = "Base64"

    func bytes(_ input: String) -> Data? {
        switch self {
        case .utf8: return Data(input.utf8)
        case .base64: return Data(base64Encoded: input.filter { !$0.isWhitespace })
        case .hex:
            let symbols = input.utf8.filter { ![9, 10, 13, 32].contains($0) }
            guard symbols.count.isMultiple(of: 2) else { return nil }
            var result = Data()
            result.reserveCapacity(symbols.count / 2)
            for index in stride(from: 0, to: symbols.count, by: 2) {
                guard let high = Self.nibble(symbols[index]), let low = Self.nibble(symbols[index + 1]) else { return nil }
                result.append((high << 4) | low)
            }
            return result
        }
    }

    private static func nibble(_ value: UInt8) -> UInt8? {
        switch value {
        case 48...57: value - 48
        case 65...70: value - 55
        case 97...102: value - 87
        default: nil
        }
    }
}
