import Foundation
import SwiftUI

@Observable @MainActor
final class MongoWorkbenchSession {
    enum WorkspaceTab: String, CaseIterable, Identifiable {
        case documents
        case aggregation
        case indexes
        case command

        var id: String { rawValue }

        var titleResource: LocalizedStringResource {
            switch self {
            case .documents: "文档浏览"
            case .aggregation: "聚合管道"
            case .indexes: "索引管理"
            case .command: "命令终端"
            }
        }
    }

    enum DocumentViewMode: String, CaseIterable, Identifiable {
        case tree
        case table

        var id: String { rawValue }

        var titleResource: LocalizedStringResource {
            switch self {
            case .tree: "树形文档"
            case .table: "扁平表格"
            }
        }
    }

    private(set) var ready = false
    private(set) var busy = false
    private(set) var pluginStatus: JDBCDriverStore.Status = .ready
    private(set) var installingPlugin = false
    var errorMessage: String?
    var statusBanner: String?

    private var connectionConfig: MongoConnectionConfig?
    private(set) var serverStatus: MongoServerStatus?
    private(set) var databases: [MongoDatabaseSummary] = []
    private(set) var collectionsByDB: [String: [MongoCollectionSummary]] = [:]
    var expandedDatabases: Set<String> = []
    var selectedDatabase: String = "admin"
    var selectedCollection: String?
    var sidebarSearchText: String = ""

    var activeTab: WorkspaceTab = .documents
    var documentViewMode: DocumentViewMode = .tree

    // Find & Pagination
    var filterText: String = "{}"
    var projectionText: String = "{}"
    var sortText: String = "{ \"_id\": -1 }"
    var pageLimit: Int = 50
    private(set) var pageSkip: Int = 0
    private(set) var totalCount: Int64 = 0
    private(set) var documents: [MongoDocumentRow] = []
    private(set) var columns: [String] = []
    var selectedDocumentID: String?

    // Aggregation Pipeline
    var pipelineStages: [MongoAggregateStageDraft] = [
        MongoAggregateStageDraft(operatorName: "$match", bodyJSON: "{}"),
        MongoAggregateStageDraft(operatorName: "$limit", bodyJSON: "50")
    ]
    private(set) var aggregateDocuments: [MongoDocumentRow] = []
    private(set) var aggregateColumns: [String] = []
    private(set) var stageMetrics: [MongoAggregateStageMetric] = []
    private(set) var runningAggregation = false

    // Indexes
    private(set) var indexes: [MongoIndexItem] = []
    private(set) var loadingIndexes = false

    // Ad-hoc Command Console
    var commandText: String = "{\n  \"dbStats\": 1\n}"
    private(set) var commandOutput: String = ""

    func refreshPluginStatus() async {
        pluginStatus = await MongoPluginStore.shared.status()
    }

    func installPlugin() async {
        guard !installingPlugin else { return }
        installingPlugin = true
        errorMessage = nil
        defer { installingPlugin = false }
        do {
            try await MongoPluginStore.shared.install()
            await refreshPluginStatus()
            statusBanner = WorkbenchLocalization.string("MongoDB 插件已安装并通过签名校验，现在可以点击右上角“连接”。")
        } catch {
            errorMessage = error.localizedDescription
            await refreshPluginStatus()
        }
    }

    func importPluginArchive(from url: URL) async {
        guard !installingPlugin else { return }
        installingPlugin = true
        errorMessage = nil
        defer { installingPlugin = false }
        do {
            try await MongoPluginStore.shared.importArchive(from: url)
            await refreshPluginStatus()
            statusBanner = WorkbenchLocalization.string("MongoDB 离线插件包已导入并通过签名校验。")
        } catch {
            errorMessage = error.localizedDescription
            await refreshPluginStatus()
        }
    }

    func connect(_ profile: ServiceProfile, password: String?) async {
        errorMessage = nil
        statusBanner = nil
        await refreshPluginStatus()
        guard pluginStatus.isAvailable else {
            ready = false
            errorMessage = MongoClientError.pluginMissing.errorDescription
            return
        }

        let cfg = MongoConnectionConfig(profile: profile, password: password)
        busy = true
        defer { busy = false }

        do {
            _ = try await MongoDaemonPool.shared.execute(op: "ping", conn: cfg)
            connectionConfig = cfg
            ready = true

            if let statusObj = try? await MongoDaemonPool.shared.execute(op: "serverStatus", conn: cfg) as? [String: Any] {
                serverStatus = MongoServerStatus.parse(statusObj)
            }
            selectedDatabase = cfg.database
            await reloadDatabases(autoSelectFirstCollection: true)
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            ready = false
            connectionConfig = nil
            errorMessage = error.localizedDescription
        }
    }

    func disconnect() {
        ready = false
        busy = false
        connectionConfig = nil
        serverStatus = nil
        databases = []
        collectionsByDB = [:]
        expandedDatabases = []
        selectedCollection = nil
        documents = []
        columns = []
        totalCount = 0
        pageSkip = 0
        aggregateDocuments = []
        stageMetrics = []
        indexes = []
        errorMessage = nil
        statusBanner = nil
    }

    func reloadDatabases(autoSelectFirstCollection: Bool = false) async {
        guard let conn = connectionConfig else { return }
        busy = true
        defer { busy = false }
        do {
            let raw = try await MongoDaemonPool.shared.execute(op: "listDatabases", conn: conn)
            guard let dict = raw as? [String: Any],
                  let arr = dict["databases"] as? [[String: Any]] else { return }
            databases = arr.map { item in
                MongoDatabaseSummary(
                    name: (item["name"] as? String) ?? "",
                    sizeOnDisk: MongoJSONHelper.int64(item["sizeOnDisk"]),
                    empty: (item["empty"] as? Bool) ?? false
                )
            }
            let targetDB: String
            if databases.contains(where: { $0.name == selectedDatabase }) {
                targetDB = selectedDatabase
            } else if let firstNonSystem = databases.first(where: { !["admin", "local", "config"].contains($0.name) }) {
                targetDB = firstNonSystem.name
            } else if let first = databases.first {
                targetDB = first.name
            } else {
                targetDB = selectedDatabase
            }
            selectedDatabase = targetDB
            expandedDatabases.insert(targetDB)
            await loadCollections(for: targetDB, autoSelectFirst: autoSelectFirstCollection)
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    func toggleDatabaseExpansion(_ dbName: String) async {
        if expandedDatabases.contains(dbName) {
            expandedDatabases.remove(dbName)
        } else {
            expandedDatabases.insert(dbName)
            if collectionsByDB[dbName] == nil {
                await loadCollections(for: dbName, autoSelectFirst: false)
            }
        }
    }

    func loadCollections(for dbName: String, autoSelectFirst: Bool) async {
        guard let conn = connectionConfig else { return }
        do {
            let raw = try await MongoDaemonPool.shared.execute(
                op: "listCollections",
                conn: conn,
                params: ["db": dbName]
            )
            guard let dict = raw as? [String: Any],
                  let arr = dict["collections"] as? [[String: Any]] else { return }
            let list = arr.map { item in
                MongoCollectionSummary(
                    db: dbName,
                    name: (item["name"] as? String) ?? "",
                    type: (item["type"] as? String) ?? "collection",
                    count: MongoJSONHelper.int64(item["count"]),
                    size: MongoJSONHelper.int64(item["size"]),
                    avgObjSize: MongoJSONHelper.int64(item["avgObjSize"]),
                    storageSize: MongoJSONHelper.int64(item["storageSize"]),
                    nindexes: MongoJSONHelper.int64(item["nindexes"])
                )
            }
            collectionsByDB[dbName] = list
            if autoSelectFirst, selectedCollection == nil, let first = list.first {
                await selectCollection(db: dbName, collection: first.name)
            }
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    func selectCollection(db: String, collection: String) async {
        selectedDatabase = db
        selectedCollection = collection
        expandedDatabases.insert(db)
        pageSkip = 0
        await runFind(resetPaging: true)
        if activeTab == .indexes {
            await reloadIndexes()
        }
    }

    func runFind(resetPaging: Bool) async {
        guard let conn = connectionConfig, let collection = selectedCollection else { return }
        if resetPaging { pageSkip = 0 }
        errorMessage = nil
        busy = true
        defer { busy = false }

        do {
            var params: [String: Any] = [
                "db": selectedDatabase,
                "collection": collection,
                "skip": pageSkip,
                "limit": max(1, min(pageLimit, 500))
            ]
            if let filterObj = try MongoJSONHelper.validateJSONObjectOrEmpty(filterText, fieldName: "Filter") {
                params["filter"] = filterObj
            }
            if let projObj = try MongoJSONHelper.validateJSONObjectOrEmpty(projectionText, fieldName: "Projection") {
                params["projection"] = projObj
            }
            if let sortObj = try MongoJSONHelper.validateJSONObjectOrEmpty(sortText, fieldName: "Sort") {
                params["sort"] = sortObj
            }

            let raw = try await MongoDaemonPool.shared.execute(op: "find", conn: conn, params: params)
            guard let dict = raw as? [String: Any] else { return }
            let rawDocs = (dict["documents"] as? [Any]) ?? []
            documents = rawDocs.enumerated().map { idx, obj in
                MongoJSONHelper.buildDocumentRow(from: obj, index: idx)
            }
            columns = (dict["columns"] as? [String]) ?? []
            totalCount = MongoJSONHelper.int64(dict["totalCount"])
            if let first = documents.first, selectedDocumentID == nil || !documents.contains(where: { $0.id == selectedDocumentID }) {
                selectedDocumentID = first.id
            }
        } catch {
            guard !isWorkbenchCancellation(error) else { return }
            errorMessage = error.localizedDescription
        }
    }

    func nextPage() async {
        guard Int64(pageSkip + pageLimit) < totalCount else { return }
        pageSkip += pageLimit
        await runFind(resetPaging: false)
    }

    func previousPage() async {
        guard pageSkip > 0 else { return }
        pageSkip = max(0, pageSkip - pageLimit)
        await runFind(resetPaging: false)
    }

    func requireConnection() -> MongoConnectionConfig? { connectionConfig }
    func setBusy(_ value: Bool) { busy = value }
    func setRunningAggregation(_ value: Bool) { runningAggregation = value }
    func setLoadingIndexes(_ value: Bool) { loadingIndexes = value }
    func applyAggregationOutput(documents: [MongoDocumentRow], columns: [String], metrics: [MongoAggregateStageMetric]) {
        aggregateDocuments = documents
        aggregateColumns = columns
        stageMetrics = metrics
    }
    func applyIndexes(_ items: [MongoIndexItem]) { indexes = items }
    func applyCommandOutput(_ text: String) { commandOutput = text }
}
