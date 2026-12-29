import AppKit
import Combine
import Foundation
import SwiftUI
import WorkbenchConnectors
import WorkbenchUI

struct DatabaseSavedQuery: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var title: String
    var sql: String
    var engineRaw: String
    var connectionID: UUID?
    var database: String
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        sql: String,
        engineRaw: String,
        connectionID: UUID? = nil,
        database: String = "",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.sql = sql
        self.engineRaw = engineRaw
        self.connectionID = connectionID
        self.database = database
        self.updatedAt = updatedAt
    }
}

struct DatabaseQueryHistoryEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let sql: String
    let engineRaw: String
    let connectionName: String
    let database: String
    let statementCount: Int
    let durationMs: Int64
    let succeeded: Bool
    let executedAt: Date

    init(
        id: UUID = UUID(),
        sql: String,
        engineRaw: String,
        connectionName: String,
        database: String,
        statementCount: Int,
        durationMs: Int64,
        succeeded: Bool,
        executedAt: Date = Date()
    ) {
        self.id = id
        self.sql = sql
        self.engineRaw = engineRaw
        self.connectionName = connectionName
        self.database = database
        self.statementCount = statementCount
        self.durationMs = durationMs
        self.succeeded = succeeded
        self.executedAt = executedAt
    }
}

@MainActor
final class DatabaseSavedQueriesStore: ObservableObject {
    static let shared = DatabaseSavedQueriesStore()
    static let historyLimit = 300

    @Published private(set) var savedQueries: [DatabaseSavedQuery] = []
    @Published private(set) var history: [DatabaseQueryHistoryEntry] = []

    private let savedURL: URL?
    private let historyURL: URL?
    private let diskWriter = QueriesDiskWriter()
    private var savedGeneration: UInt64 = 0
    private var historyGeneration: UInt64 = 0

    private actor QueriesDiskWriter {
        private var latestSavedGen: UInt64 = 0
        private var latestHistoryGen: UInt64 = 0

        func writeSaved(_ items: [DatabaseSavedQuery], to url: URL, generation: UInt64) {
            guard generation >= latestSavedGen else { return }
            latestSavedGen = generation
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(items) {
                try? data.write(to: url, options: .atomic)
            }
        }

        func writeHistory(_ items: [DatabaseQueryHistoryEntry], to url: URL, generation: UInt64) {
            guard generation >= latestHistoryGen else { return }
            latestHistoryGen = generation
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(items) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.fastshell.workbench", isDirectory: true)
        self.savedURL = base?.appendingPathComponent("SavedSQLQueries-v1.json")
        self.historyURL = base?.appendingPathComponent("SQLQueryHistory-v1.json")
        load()
    }

    @discardableResult
    func saveQuery(
        id: UUID? = nil,
        title: String,
        sql: String,
        engine: JDBCEngine?,
        connectionID: UUID?,
        database: String
    ) -> DatabaseSavedQuery {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = cleanTitle.isEmpty ? Self.suggestedTitle(from: sql) : cleanTitle
        let now = Date()
        if let id, let idx = savedQueries.firstIndex(where: { $0.id == id }) {
            savedQueries[idx].title = finalTitle
            savedQueries[idx].sql = sql
            savedQueries[idx].engineRaw = engine?.rawValue ?? savedQueries[idx].engineRaw
            savedQueries[idx].connectionID = connectionID
            savedQueries[idx].database = database
            savedQueries[idx].updatedAt = now
            let updated = savedQueries[idx]
            savedQueries.sort { $0.updatedAt > $1.updatedAt }
            persistSaved()
            return updated
        }
        let created = DatabaseSavedQuery(
            id: id ?? UUID(),
            title: finalTitle,
            sql: sql,
            engineRaw: engine?.rawValue ?? "",
            connectionID: connectionID,
            database: database,
            updatedAt: now
        )
        savedQueries.insert(created, at: 0)
        persistSaved()
        return created
    }

    func deleteSavedQuery(_ id: UUID) {
        savedQueries.removeAll { $0.id == id }
        persistSaved()
    }

    func recordHistory(
        sql: String,
        engine: JDBCEngine?,
        connectionName: String,
        database: String,
        statementCount: Int,
        durationMs: Int64,
        succeeded: Bool
    ) {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let clipped = trimmed.count > 64_000 ? String(trimmed.prefix(64_000)) : trimmed
        let entry = DatabaseQueryHistoryEntry(
            sql: clipped,
            engineRaw: engine?.rawValue ?? "",
            connectionName: connectionName,
            database: database,
            statementCount: max(1, statementCount),
            durationMs: max(0, durationMs),
            succeeded: succeeded
        )
        history.insert(entry, at: 0)
        if history.count > Self.historyLimit {
            history.removeLast(history.count - Self.historyLimit)
        }
        persistHistory()
    }

    func clearHistory() {
        history.removeAll()
        persistHistory()
    }

    func exportSavedQueriesData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(savedQueries)
    }

    func importSavedQueriesData(_ data: Data, merge: Bool = true) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let incoming = try decoder.decode([DatabaseSavedQuery].self, from: data)
        if !merge {
            savedQueries = incoming.sorted { $0.updatedAt > $1.updatedAt }
        } else {
            var byID = Dictionary(uniqueKeysWithValues: savedQueries.map { ($0.id, $0) })
            for item in incoming {
                if let existing = byID[item.id], existing.updatedAt > item.updatedAt {
                    continue
                }
                byID[item.id] = item
            }
            savedQueries = byID.values.sorted { $0.updatedAt > $1.updatedAt }
        }
        persistSaved()
    }

    static func suggestedTitle(from sql: String) -> String {
        let firstLine = sql
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("--") } ?? "SQL Query"
        return String(firstLine.prefix(42))
    }

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let savedURL, let data = try? Data(contentsOf: savedURL), data.count <= 8_388_608,
           let items = try? decoder.decode([DatabaseSavedQuery].self, from: data) {
            savedQueries = items.sorted { $0.updatedAt > $1.updatedAt }
        }
        if let historyURL, let data = try? Data(contentsOf: historyURL), data.count <= 16_777_216,
           let items = try? decoder.decode([DatabaseQueryHistoryEntry].self, from: data) {
            history = Array(items.prefix(Self.historyLimit))
        }
    }

    private func persistSaved() {
        guard let savedURL else { return }
        savedGeneration &+= 1
        let generation = savedGeneration
        let snapshot = savedQueries
        let writer = diskWriter
        Task(priority: .utility) {
            await writer.writeSaved(snapshot, to: savedURL, generation: generation)
        }
    }

    private func persistHistory() {
        guard let historyURL else { return }
        historyGeneration &+= 1
        let generation = historyGeneration
        let snapshot = history
        let writer = diskWriter
        Task(priority: .utility) {
            await writer.writeHistory(snapshot, to: historyURL, generation: generation)
        }
    }
}

struct DatabaseSaveQueryPromptSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    let initialTitle: String
    let sqlPreview: String
    let onSave: (String) -> Void
    @State private var title: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("保存 SQL 查询").font(.system(size: 14, weight: .semibold))
            WorkbenchField(
                label: WorkbenchLocalization.string("查询名称", locale: locale),
                text: $title,
                placeholder: WorkbenchLocalization.string("例如：近 7 天慢订单排查", locale: locale)
            )
            Text(verbatim: String(sqlPreview.prefix(280)))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(PanelPalette.muted)
                .lineLimit(4)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Spacer()
                WorkbenchAction("取消", compact: true) { dismiss() }
                WorkbenchAction("保存", primary: true, compact: true, shortcut: .defaultAction) {
                    onSave(title)
                    dismiss()
                }
                .disabled(sqlPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 420)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear { title = initialTitle }
    }
}

struct DatabaseSavedQueriesBrowserSheet: View {
    enum Tab: String, CaseIterable { case saved, history }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @ObservedObject var store: DatabaseSavedQueriesStore = .shared
    var initialTab: Tab = .saved
    let onSelectSQL: (_ sql: String, _ savedQuery: DatabaseSavedQuery?, _ inNewTab: Bool) -> Void

    @State private var tab: Tab = .saved
    @State private var searchText = ""

    private var filteredSaved: [DatabaseSavedQuery] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.savedQueries }
        return store.savedQueries.filter {
            $0.title.lowercased().contains(q) || $0.sql.lowercased().contains(q) || $0.database.lowercased().contains(q)
        }
    }

    private var filteredHistory: [DatabaseQueryHistoryEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.history }
        return store.history.filter {
            $0.sql.lowercased().contains(q) || $0.connectionName.lowercased().contains(q) || $0.database.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("已保存查询与执行历史", systemImage: "bookmark.square")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if tab == .history && !store.history.isEmpty {
                    WorkbenchAction("清空历史", compact: true) { store.clearHistory() }
                }
                WorkbenchAction("关闭", compact: true) { dismiss() }
            }

            HStack(spacing: 8) {
                modeChip("已保存查询 (\(store.savedQueries.count))", active: tab == .saved) { tab = .saved }
                modeChip("执行历史 (\(store.history.count))", active: tab == .history) { tab = .history }
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                    TextField(WorkbenchLocalization.string("搜索名称、库名或 SQL…", locale: locale), text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                }
                .padding(.horizontal, 8)
                .frame(width: 240, height: 26)
                .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 5))
            }

            DatabaseRule()

            if tab == .saved {
                savedListView
            } else {
                historyListView
            }
        }
        .padding(16)
        .frame(width: 680, height: 480)
        .background(PanelPalette.surface)
        .foregroundStyle(PanelPalette.ink)
        .onAppear { tab = initialTab }
    }

    @ViewBuilder
    private var savedListView: some View {
        if filteredSaved.isEmpty {
            Text("暂无已保存查询。在 SQL 编辑器按 ⌘S 即可命名保存常用查询。")
                .font(.system(size: 12))
                .foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(filteredSaved) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Text(verbatim: item.title).font(.system(size: 12, weight: .semibold))
                                if !item.engineRaw.isEmpty {
                                    Text(verbatim: item.engineRaw)
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(PanelPalette.accent)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(PanelPalette.selected, in: Capsule())
                                }
                                if !item.database.isEmpty {
                                    Text(verbatim: item.database).font(.system(size: 11)).foregroundStyle(PanelPalette.muted)
                                }
                                Spacer()
                                Text(item.updatedAt, style: .date).font(.system(size: 10)).foregroundStyle(PanelPalette.muted)
                                WorkbenchAction("回填当前页", compact: true) {
                                    onSelectSQL(item.sql, item, false)
                                    dismiss()
                                }
                                WorkbenchAction("新建标签打开", primary: true, compact: true) {
                                    onSelectSQL(item.sql, item, true)
                                    dismiss()
                                }
                                DatabaseIconButton("trash", "删除已保存查询") {
                                    store.deleteSavedQuery(item.id)
                                }
                            }
                            Text(verbatim: item.sql)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(PanelPalette.muted)
                                .lineLimit(3)
                        }
                        .padding(10)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var historyListView: some View {
        if filteredHistory.isEmpty {
            Text("暂无 SQL 执行记录。")
                .font(.system(size: 12))
                .foregroundStyle(PanelPalette.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(filteredHistory) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(item.succeeded ? PanelPalette.good : PanelPalette.error)
                                    .frame(width: 7, height: 7)
                                Text(verbatim: item.connectionName.isEmpty ? item.database : "\(item.connectionName) · \(item.database)")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("\(item.durationMs) ms")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(PanelPalette.muted)
                                Spacer()
                                Text(item.executedAt.formatted(date: .abbreviated, time: .standard))
                                    .font(.system(size: 10))
                                    .foregroundStyle(PanelPalette.muted)
                                WorkbenchAction("复制", compact: true) {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(item.sql, forType: .string)
                                }
                                WorkbenchAction("回填编辑器", primary: true, compact: true) {
                                    onSelectSQL(item.sql, nil, false)
                                    dismiss()
                                }
                            }
                            Text(verbatim: item.sql)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(PanelPalette.ink)
                                .lineLimit(3)
                        }
                        .padding(10)
                        .background(PanelPalette.listing, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    private func modeChip(_ title: LocalizedStringResource, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 25)
        }
        .buttonStyle(WorkbenchButton(
            ink: active ? PanelPalette.accent : PanelPalette.muted,
            fill: active ? PanelPalette.selected : PanelPalette.listing
        ))
    }
}
