import AppKit
import Foundation
import SwiftUI
import WorkbenchConnectors
import WorkbenchCore

/// A connection tab owns its connection tree and documents. Each open database gets a dedicated
/// browsing worker; handwritten SQL gets a separate worker so its transaction state cannot
/// be committed or rolled back by a grid edit.
@MainActor final class DatabaseSessionModel: ObservableObject {
    @Published var profile: JDBCProfile?
    @Published private(set) var connected = false
    @Published var databases: [String] = []
    @Published var databasesLimited = false
    @Published var databaseCursor: JDBCTreeCursor?
    @Published var branches: [String: DatabaseTreeBranch] = [:]
    @Published var expandedDatabases: Set<String> = []
    @Published var activeDatabase: String? {
        didSet {
            if oldValue.map({ Data($0.utf8) }) != activeDatabase.map({ Data($0.utf8) }) {
                aiSelection = UUID()
                if profile?.isServer == true, let activeDatabase { didSelectCatalog?(activeDatabase) }
            }
        }
    }
    @Published var documents: [DatabaseDocument] = []
    @Published var activeDocumentID: UUID? {
        didSet { if oldValue != activeDocumentID { aiSelection = UUID() } }
    }
    @Published private(set) var object: JDBCObject?
    @Published private(set) var inspectedDatabase: String?
    @Published private(set) var columns: TabularResult?
    @Published private(set) var definition: JDBCDDL?
    @Published private(set) var detailFailure: String?
    @Published var editDraft: DatabaseEditDraft?
    @Published var rowDraft: DatabaseRowDraft?
    @Published var stagedGridEdit: DatabaseStagedGridEdit?
    @Published var tableChangesets: [UUID: DatabaseTableChangeset] = [:]
    @Published var activeInsertFocus: DatabaseInsertCellFocus?
    @Published private(set) var operation: LocalizedStringResource?
    @Published private(set) var canCancelQuery = false
    @Published var sqliteReadWrite = false
    @Published var failure: String?
    @Published var notice: String?
    @Published var activeCatalogModal: DatabaseCatalogModal?
    @Published var activeTableModal: DatabaseTableModal?
    @Published var activeTransferModal: DatabaseTransferModal?
    @Published var showSessionMonitor = false
    @Published var showSavedQueriesSheet = false
    @Published var saveQueryPromptDocumentID: UUID?
    @Published var showValueInspector = false
    @Published var inspectedCell: DatabaseInspectedCell?
    @Published var clientReadOnlyLock = false
    @Published var requestedInspectorDDL = false
    @Published var externalFilterRevealToken = UUID()
    @Published var explainPlanModal: (sql: String, plan: JDBCExplainQueryResponse)?
    @Published var dumpModalDatabase: String?
    @Published var schemaDiffModalDatabase: String?
    @Published var showFileSQLModal = false
    @Published var pendingDatabaseSwitchAfterTx: String?
    @Published var extendedObjectsByDB: [String: [JDBCExtendedObjectItem]] = [:]
    @Published var loadingExtendedObjectsDBs: Set<String> = []

    weak var catalog: DatabaseWorkbenchModel?
    private var catalogWorker: JDBCSession?
    var browseWorkers: [String: JDBCSession] = [:]
    var queryWorkers: [String: JDBCSession] = [:]
    var sessionPassword: String?
    private var sqliteAISource: DatabaseAISQLite.Source?
    var queryNumber = 0
    private(set) var job: Task<Void, Never>?
    private var generation = UUID()
    private var aiSelection = UUID()
    private let slots: WorkbenchConnectionSlots
    private var slot: UUID?
    private var retirement: (id: UUID, task: Task<Void, Never>)?
    private var requestedCatalog: String?
    var didSelectCatalog: ((String?) -> Void)?
    var recentCatalog: String? { profile?.isServer == true ? (activeDatabase ?? requestedCatalog) : nil }

    init(slots: WorkbenchConnectionSlots) { self.slots = slots }

    private let branchLimit = 6
    let documentLimit = 20
    var completionFields: [String: [JDBCRelationIdentity: [String]]] = [:]
    private var metadataEpochs: [String: UUID] = [:]

    var hasWriteDraft: Bool {
        editDraft != nil || rowDraft != nil || stagedGridEdit != nil ||
            tableChangesets.values.contains(where: { !$0.isEmpty })
    }

    func dismissFailure() {
        failure = nil
    }

    func changeset(for documentID: UUID) -> DatabaseTableChangeset? {
        guard let cs = tableChangesets[documentID], !cs.isEmpty else { return nil }
        return cs
    }

    func hasPendingInlineChanges(for documentID: UUID) -> Bool {
        if let editDraft, editDraft.document == documentID, editDraft.hasChanges { return true }
        if let cs = tableChangesets[documentID], !cs.isEmpty { return true }
        if let rowDraft, rowDraft.document == documentID { return true }
        if let stagedGridEdit, stagedGridEdit.document == documentID { return true }
        return false
    }
    var activeDocument: DatabaseDocument? { documents.first { $0.id == activeDocumentID } }
    var databaseTitle: String? {
        if let doc = activeDocument {
            if case .users = doc.content { return activeDatabase.map(databaseLabel) }
            return databaseLabel(doc.database)
        }
        return activeDatabase.map(databaseLabel)
    }
    var canCreateQuery: Bool { connected && job == nil && activeDatabase != nil }

    func databaseLabel(_ name: String) -> String {
        profile?.engine == .sqlite ? URL(fileURLWithPath: name).lastPathComponent : name
    }

    func select(_ profile: JDBCProfile, catalog: DatabaseWorkbenchModel, reopening name: String? = nil) {
        guard !connected, operation == nil else { return }
        self.catalog = catalog
        self.profile = profile
        self.sqliteReadWrite = profile.sqliteWritable
        self.clientReadOnlyLock = EnvironmentContextStore.shared.effectiveTier(connectionID: profile.id, groupID: profile.groupID) == .prod
        if profile.isServer, let name { requestedCatalog = name }
        if catalog.ready(profile.engine) { open() }
    }

    func prepareRestored(_ profile: JDBCProfile, catalog: DatabaseWorkbenchModel, reopening name: String? = nil) {
        guard !connected, operation == nil else { return }
        self.catalog = catalog
        self.profile = profile
        self.sqliteReadWrite = profile.sqliteWritable
        self.clientReadOnlyLock = EnvironmentContextStore.shared.effectiveTier(connectionID: profile.id, groupID: profile.groupID) == .prod
        if profile.isServer, let name { requestedCatalog = name }
    }

    func open(enteredPassword: String = "") {
        guard let profile, let catalog, catalog.ready(profile.engine), !connected, job == nil else { return }
        let retirement = retirement?.task
        work("正在连接") {
            await retirement?.value
            try Task.checkCancellation()
            guard let slot = self.slots.acquire() else {
                throw JDBCError(localizing: "最多可同时连接 10 个数据库。请先断开一个，再重试。")
            }
            self.slot = slot
            catalog.setInUse(slot, true)
            let password = try await catalog.resolvePassword(profile, entered: enteredPassword)
            try Task.checkCancellation()
            let sqliteSource = profile.engine == .sqlite ? try? DatabaseAISQLite.Source(path: profile.database) : nil
            let next = try await catalog.openWorker(for: profile, password: password,
                                                    sqliteWritableOverride: profile.engine == .sqlite ? self.sqliteReadWrite : nil)
            do {
                if profile.isServer {
                    let page = try await next.databases()
                    try Task.checkCancellation()
                    self.catalogWorker = next
                    (self.databases, self.databaseCursor, self.databasesLimited) = (page.items, page.next, page.limited)
                } else {
                    let page = try await next.objects()
                    try Task.checkCancellation()
                    let name = profile.database
                    self.databases = [name]
                    self.browseWorkers[name] = next
                    self.branches[name] = DatabaseTreeBranch(page)
                    self.activeDatabase = name
                    self.expandedDatabases.insert(name)
                }
                if let sqliteSource, (try? DatabaseAISQLite.Source(path: profile.database)) == sqliteSource {
                    self.sqliteAISource = sqliteSource
                }
                self.sessionPassword = password
                self.connected = true
            } catch {
                await next.close()
                throw error
            }
        }
    }

    func reloadDatabases() {
        guard let worker = catalogWorker else { return }
        work("正在读取数据库") {
            var page = try await worker.databases()
            var names = page.items
            while names.count < self.databases.count, let cursor = page.next {
                try Task.checkCancellation()
                page = try await worker.databases(after: cursor)
                names += page.items
            }
            try Task.checkCancellation()
            let listed = Set(names)
            let openButUnlisted = self.databases.filter { self.branches[$0] != nil && !listed.contains($0) }
            (self.databases, self.databaseCursor, self.databasesLimited) = (names + openButUnlisted, page.next, page.limited)
        }
    }

    func loadMoreDatabases() {
        guard !hasWriteDraft, let worker = catalogWorker, let cursor = databaseCursor else { return }
        work("正在读取数据库") {
            let page = try await worker.databases(after: cursor)
            try Task.checkCancellation()
            // Refresh may pin open databases that are not in the pages read so far.
            let listed = Set(self.databases)
            self.databases += page.items.filter { !listed.contains($0) }
            (self.databaseCursor, self.databasesLimited) = (page.next, page.limited)
        }
    }

    func toggleDatabase(_ name: String) {
        guard job == nil, !hasWriteDraft else { return }
        if expandedDatabases.remove(name) == nil { chooseDatabase(name) }
    }

    func chooseDatabase(_ name: String, bypassTxGuard: Bool = false) {
        guard connected, job == nil, !hasWriteDraft, databases.contains(name) else { return }
        if !bypassTxGuard, activeDatabase != name,
           documents.contains(where: { doc in
               guard doc.database != name, case let .query(q) = doc.content else { return false }
               return q.inTransaction && !q.autoCommit
           }) {
            pendingDatabaseSwitchAfterTx = name
            return
        }
        if branches[name] != nil {
            expandedDatabases.insert(name)
            if activeDocument?.database != name { activeDocumentID = nil; clearInspection() }
            activeDatabase = name
            return
        }
        guard browseWorkers.count < branchLimit else {
            failure = WorkbenchLocalization.string("最多同时打开 \(branchLimit) 个数据库。可右键关闭不使用的库。")
            return
        }
        work("正在打开数据库") {
            let next = try await self.connect(to: name)
            do {
                let page = try await next.objects()
                try Task.checkCancellation()
                self.browseWorkers[name] = next
                self.branches[name] = DatabaseTreeBranch(page)
                self.expandedDatabases.insert(name)
                self.activeDatabase = name
                self.activeDocumentID = nil
                self.clearInspection()
            } catch {
                await next.close()
                throw error
            }
        }
    }

    func reloadObjects(in name: String) {
        guard let worker = browseWorkers[name], let branch = branches[name], !hasWriteDraft else { return }
        work("正在刷新对象") {
            self.invalidateCompletion(in: name)
            self.branches[name] = try await self.refreshBranch(on: worker, retaining: branch.items.count)
            self.invalidatePages(in: name, resetRules: true)
            if self.inspectedDatabase == name { self.clearInspection() }
            if let document = self.activeDocument, document.database == name, case let .table(table) = document.content {
                try await self.readPage(document.id, database: name, table: table)
            }
        }
    }

    func loadMoreObjects(in name: String) {
        guard !hasWriteDraft, let worker = browseWorkers[name], var branch = branches[name], let cursor = branch.next else { return }
        work("正在加载更多对象") {
            let page = try await worker.objects(after: cursor)
            try Task.checkCancellation()
            branch.append(page)
            self.branches[name] = branch
        }
    }

    func refreshBranch(on worker: JDBCSession, retaining count: Int) async throws -> DatabaseTreeBranch {
        var branch = DatabaseTreeBranch(try await worker.objects())
        while branch.items.count < count, let cursor = branch.next {
            try Task.checkCancellation()
            branch.append(try await worker.objects(after: cursor))
        }
        try Task.checkCancellation()
        return branch
    }

    func closeDatabase(_ name: String) {
        guard job == nil, !hasWriteDraft else { return }
        releaseDatabase(name)
    }

    func inspect(_ item: JDBCObject, in name: String) {
        guard let worker = browseWorkers[name], job == nil, !hasWriteDraft,
              branches[name]?.items.contains(item) == true else { return }
        if object == item, inspectedDatabase == name, columns != nil { return }
        work("正在读取列结构", inspection: true) {
            try await self.inspect(item, in: name, using: worker)
        }
    }

    func inspectDDL(_ item: JDBCObject, in name: String) {
        guard let worker = browseWorkers[name], job == nil, !hasWriteDraft,
              branches[name]?.items.contains(item) == true else { return }
        requestedInspectorDDL = true
        if object == item, inspectedDatabase == name, definition != nil { return }
        work("正在读取定义", inspection: true) {
            if self.object != item || self.inspectedDatabase != name || self.columns == nil {
                try await self.inspect(item, in: name, using: worker)
            }
            self.requestedInspectorDDL = true
            let ddl = try await worker.definition(of: item.id)
            try Task.checkCancellation()
            self.definition = ddl
        }
    }

    func completionRevision(in database: String) -> UUID? { metadataEpochs[database] }

    func sqlColumns(for object: JDBCObject, in database: String) async -> [String] {
        let key = object.identity
        if let cached = completionFields[database]?[key] { return cached }
        guard !Task.isCancelled, !hasWriteDraft, let worker = browseWorkers[database],
              let live = liveObject(key, in: database) else { return [] }
        let epoch = metadataEpochs[database]
        // A keystroke can cancel a completion request, but must not close the shared browse worker.
        let read = Task { try await worker.completionColumns(of: live.id) }
        guard let names = try? await read.value, browseWorkers[database] === worker,
              metadataEpochs[database] == epoch else { return [] }
        if (completionFields[database]?.count ?? 0) >= 96 { completionFields[database] = [:] }
        completionFields[database, default: [:]][key] = names
        return names
    }

    func invalidateCompletion(in database: String) {
        completionFields.removeValue(forKey: database)
        metadataEpochs[database] = UUID()
    }

    func loadDefinition() {
        guard let name = inspectedDatabase, let worker = browseWorkers[name], let object, definition == nil else { return }
        detailFailure = nil
        work("正在读取定义", inspection: true) {
            let definition = try await worker.definition(of: object.id)
            try Task.checkCancellation()
            self.definition = definition
        }
    }

    func openTable(_ item: JDBCObject, in name: String) {
        guard branches[name]?.items.contains(item) == true, job == nil, !hasWriteDraft else { return }
        let key = item.identity
        if let existing = documents.first(where: { document in
            guard document.database == name, case let .table(table) = document.content else { return false }
            return table.object == key
        }) {
            activateDocument(existing.id)
            return
        }
        guard documents.count < documentLimit else { failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。"); return }
        let document = DatabaseDocument(database: name, content: .table(DatabaseTableDocument(object: key)))
        documents.append(document)
        activateDocument(document.id)
    }

    func createQuery(in database: String? = nil) {
        guard job == nil, !hasWriteDraft, let name = database ?? activeDatabase, branches[name] != nil else { return }
        guard documents.count < documentLimit else { failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。"); return }
        queryNumber += 1
        let document = DatabaseDocument(database: name, content: .query(DatabaseQueryDocument(number: queryNumber)))
        documents.append(document)
        activateDocument(document.id)
    }

    func openUsersManager() {
        guard connected, job == nil, !hasWriteDraft,
              let engine = profile?.engine, DatabaseUserSQL.supportsUserManagement(engine) else { return }
        if let existing = documents.first(where: { if case .users = $0.content { return true } else { return false } }) {
            activateDocument(existing.id)
            return
        }
        guard documents.count < documentLimit else {
            failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
            return
        }
        let db = activeDatabase ?? databases.first ?? profile?.database ?? ""
        let document = DatabaseDocument(database: db, content: .users)
        documents.append(document)
        activateDocument(document.id)
    }

    func activateDocument(_ id: UUID) {
        guard job == nil, !hasWriteDraft, let document = documents.first(where: { $0.id == id }) else { return }
        activeDocumentID = id
        if case .users = document.content {
            failure = nil
            notice = nil
            clearInspection()
            return
        }
        activeDatabase = document.database
        expandedDatabases.insert(document.database)
        failure = nil
        notice = nil
        switch document.content {
        case .query, .users: clearInspection()
        case let .structure(structureDoc):
            clearInspection()
            if !structureDoc.isNewTable && structureDoc.structure == nil {
                work("正在读取表结构") {
                    try await self.loadStructure(id: id, database: document.database, objectKey: structureDoc.object)
                }
            }
        case let .table(table):
            guard let item = liveObject(table.object, in: document.database), let worker = browseWorkers[document.database] else {
                failure = WorkbenchLocalization.string("该对象不再可用。请在左侧刷新后重新打开。")
                clearInspection()
                return
            }
            let readStructure = inspectedDatabase != document.database || object != item || columns == nil
            if table.page == nil || readStructure {
                work(table.page == nil ? "正在读取数据" : "正在读取列结构", inspection: table.page != nil) {
                    if table.page == nil { try await self.readPage(id, database: document.database, table: table) }
                    if readStructure {
                        do { try await self.inspect(item, in: document.database, using: worker) }
                        catch { try Task.checkCancellation(); self.detailFailure = error.localizedDescription }
                    }
                }
            }
        }
    }

    func closeDocument(_ id: UUID) {
        guard job == nil, let index = documents.firstIndex(where: { $0.id == id }) else { return }
        if editDraft?.document == id { editDraft = nil }
        if rowDraft?.document == id { rowDraft = nil }
        if stagedGridEdit?.document == id { stagedGridEdit = nil }
        tableChangesets.removeValue(forKey: id)
        activeInsertFocus = nil
        documents.remove(at: index)
        guard activeDocumentID == id else { return }
        if let next = documents.indices.contains(index) ? documents[index] : documents.last { activateDocument(next.id) }
        else { activeDocumentID = nil; clearInspection() }
    }

    func setSQL(_ sql: String, document id: UUID) {
        update(id) { content in
            guard case var .query(query) = content else { return }
            query.sql = sql
            content = .query(query)
        }
    }

    func canUseAISQL(document id: UUID, database: String, revision: UUID?) -> Bool {
        guard connected, job == nil, !hasWriteDraft, let active = activeDocument,
              active.id == id, active.database.utf8.elementsEqual(database.utf8),
              completionRevision(in: database) == revision, case .query = active.content else { return false }
        return true
    }

    func aiScope(for document: DatabaseDocument) -> DatabaseAITaskScope? {
        let revision = completionRevision(in: document.database)
        guard let dialect = DatabaseSQLDialect.forAI(profile?.engine),
              canUseAISQL(document: document.id, database: document.database, revision: revision) else { return nil }
        return .init(generation: generation, document: document.id, database: document.database, revision: revision, selection: aiSelection, dialect: dialect)
    }

    func permitsAI(_ scope: DatabaseAITaskScope) -> Bool {
        generation == scope.generation && aiSelection == scope.selection &&
            DatabaseSQLDialect.forAI(profile?.engine) == scope.dialect &&
            canUseAISQL(document: scope.document, database: scope.database, revision: scope.revision)
    }

    func openAIAccess(_ scope: DatabaseAITaskScope) async throws -> DatabaseAIAccess {
        try Task.checkCancellation()
        guard permitsAI(scope), let profile else { throw DatabaseAIError.scopeChanged }
        if scope.dialect == .sqlite {
            guard scope.database.utf8.elementsEqual(profile.database.utf8) else { throw DatabaseAIError.scopeChanged }
            guard let sqliteAISource, let current = try? DatabaseAISQLite.Source(path: profile.database) else {
                throw DatabaseAIError.readOnlyUnavailable
            }
            guard current == sqliteAISource else { throw DatabaseAIError.scopeChanged }
            return DatabaseAISQLite(source: sqliteAISource).access()
        }
        guard profile.isServer || scope.database.utf8.elementsEqual(profile.database.utf8) else { throw DatabaseAIError.scopeChanged }
        let worker = try await connect(to: scope.database)
        guard permitsAI(scope), !Task.isCancelled else {
            await worker.close()
            try Task.checkCancellation()
            throw DatabaseAIError.scopeChanged
        }
        return DatabaseAIJDBCCatalog(worker: worker, dialect: scope.dialect, database: scope.database).access()
    }

    @discardableResult
    func insertAIDraft(_ proposal: DatabaseAISQLProposal, document id: UUID, database: String, revision: UUID?) -> Bool {
        guard canUseAISQL(document: id, database: database, revision: revision),
              let document = activeDocument, case let .query(query) = document.content else { return false }
        setSQL(proposal.appending(to: query.sql), document: id)
        notice = WorkbenchLocalization.string("SQL 草稿已插入，未执行。")
        LocalDiagnostics.note(.usage(feature: .sqlDraft, action: .adopted))
        return true
    }

    func run(_ sql: String, document id: UUID) {
        runMultiStatement(sql, document: id)
    }

    func ensureQueryWorker(for name: String) async throws -> JDBCSession {
        if let existing = queryWorkers[name] { return existing }
        let worker = try await connect(to: name)
        try Task.checkCancellation()
        queryWorkers[name] = worker
        return worker
    }

    func disconnect() {
        generation = UUID()
        let pending = job
        pending?.cancel()
        canCancelQuery = false
        job = nil
        operation = nil
        connected = false
        requestedCatalog = nil
        databases = []
        databasesLimited = false
        databaseCursor = nil
        branches = [:]
        expandedDatabases = []
        activeDatabase = nil
        activeDocumentID = nil
        documents = []
        queryNumber = 0
        sessionPassword = nil
        sqliteAISource = nil
        failure = nil
        notice = nil
        editDraft = nil
        rowDraft = nil
        stagedGridEdit = nil
        tableChangesets = [:]
        activeInsertFocus = nil
        activeCatalogModal = nil
        activeTableModal = nil
        explainPlanModal = nil
        dumpModalDatabase = nil
        schemaDiffModalDatabase = nil
        pendingDatabaseSwitchAfterTx = nil
        extendedObjectsByDB = [:]
        loadingExtendedObjectsDBs = []
        requestedInspectorDDL = false
        completionFields = [:]
        metadataEpochs = [:]
        clearInspection()
        let workers = Array(browseWorkers.values) + Array(queryWorkers.values) + [catalogWorker].compactMap { $0 }
        catalogWorker = nil
        browseWorkers = [:]
        queryWorkers = [:]
        if let slot {
            self.slot = nil
            let id = UUID()
            retirement = (id, Task { [weak self, slots, catalog] in
                for worker in workers { await worker.close() }
                await pending?.value
                catalog?.setInUse(slot, false)
                slots.release(slot)
                if self?.retirement?.id == id { self?.retirement = nil }
            })
        }
    }

    func cancel() {
        if canCancelQuery { job?.cancel(); return }
        disconnect()
        failure = WorkbenchLocalization.string("已取消并关闭连接。已提交到数据库的操作不会自动回滚。")
    }

    func close() { disconnect(); profile = nil }

    func connect(to database: String) async throws -> JDBCSession {
        guard let profile, let catalog, let password = sessionPassword else { throw JDBCError(WorkbenchLocalization.string("数据库连接已关闭。")) }
        let target = profile.isServer ? profile.using(database: database) : profile
        return try await catalog.openWorker(for: target, password: password,
                                            sqliteWritableOverride: profile.engine == .sqlite ? sqliteReadWrite : nil)
    }

    func liveObject(_ key: JDBCRelationIdentity, in database: String) -> JDBCObject? {
        branches[database]?.items.first { $0.identity == key }
    }

    func clearInspection() {
        object = nil
        inspectedDatabase = nil
        columns = nil
        definition = nil
        detailFailure = nil
    }

    func inspect(_ item: JDBCObject, in name: String, using worker: JDBCSession) async throws {
        clearInspection()
        object = item
        inspectedDatabase = name
        let fields = try await worker.columns(of: item.id)
        try Task.checkCancellation()
        columns = fields
    }

    func readPage(_ id: UUID, database: String, table: DatabaseTableDocument) async throws {
        guard let worker = browseWorkers[database], let item = liveObject(table.object, in: database) else {
            throw JDBCError(localizing: "该表或视图不再可用。请刷新左侧对象树。")
        }
        let page = try await worker.browse(item.id, table.request)
        try Task.checkCancellation()
        var colMeta = table.columnMeta
        var fkMap = table.foreignKeysByColumn
        var pkCols = table.primaryKeyColumns
        if colMeta.count != page.result.columns.count {
            if let structure = try? await worker.tableStructure(handle: item.id, schema: item.schema, table: item.name),
               !structure.columns.isEmpty {
                colMeta = structure.columns.map {
                    DatabaseColumnMeta(name: $0.name, dataType: $0.dataType, nullable: $0.nullable, comment: $0.comment)
                }
                pkCols = structure.columns.filter(\.isPrimaryKey).map(\.name)
                var nextFK: [String: DatabaseForeignKeyTarget] = [:]
                for fk in structure.foreignKeys {
                    let target = DatabaseForeignKeyTarget(
                        sourceColumns: fk.columns,
                        refSchema: fk.refSchema,
                        refTable: fk.refTable,
                        refColumns: fk.refColumns
                    )
                    for colName in fk.columns {
                        nextFK[colName] = target
                    }
                }
                fkMap = nextFK
            } else if let colRes = try? await worker.columns(of: item.id) {
                let parsed: [DatabaseColumnMeta] = colRes.rows.compactMap { row in
                    guard row.count >= 5 else { return nil }
                    return DatabaseColumnMeta(
                        name: row[0].value,
                        dataType: row[1].value,
                        nullable: row[2].value.uppercased() == "YES",
                        comment: row[4].kind == .null ? "" : row[4].value
                    )
                }
                if !parsed.isEmpty { colMeta = parsed }
            }
        }
        try Task.checkCancellation()
        var replacement = table
        replacement.page = page
        replacement.columnMeta = colMeta
        replacement.foreignKeysByColumn = fkMap
        replacement.primaryKeyColumns = pkCols
        update(id) { $0 = .table(replacement) }
    }

    func changeTable(_ id: UUID, change: (inout DatabaseTableDocument) -> Void) {
        guard job == nil, !hasWriteDraft, let document = documents.first(where: { $0.id == id }),
              case var .table(table) = document.content else { return }
        change(&table)
        work("正在读取数据") {
            try await self.readPage(id, database: document.database, table: table)
        }
    }

    func update(_ id: UUID, _ updateContent: (inout DatabaseDocument.Content) -> Void) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        updateContent(&documents[index].content)
    }

    func invalidatePages(in name: String, resetRules: Bool = false, except preserved: UUID? = nil) {
        for document in documents where document.database == name && document.id != preserved {
            tableChangesets.removeValue(forKey: document.id)
            update(document.id) { content in
                guard case var .table(table) = content else { return }
                table.page = nil
                if resetRules {
                    table.request = JDBCTableRequest(size: table.request.size)
                    table.previousOffsets = []
                }
                content = .table(table)
            }
        }
    }

    private func releaseDatabase(_ name: String) {
        let grid = browseWorkers.removeValue(forKey: name)
        let query = queryWorkers.removeValue(forKey: name)
        branches.removeValue(forKey: name)
        expandedDatabases.remove(name)
        invalidateCompletion(in: name)
        let removed = Set(documents.filter {
            if case .users = $0.content { return false }
            return $0.database == name
        }.map(\.id))
        if let draft = rowDraft, removed.contains(draft.document) { rowDraft = nil }
        if let draft = editDraft, removed.contains(draft.document) { editDraft = nil }
        if let staged = stagedGridEdit, removed.contains(staged.document) { stagedGridEdit = nil }
        for id in removed { tableChangesets.removeValue(forKey: id) }
        activeInsertFocus = nil
        documents.removeAll { removed.contains($0.id) }
        if activeDatabase == name {
            activeDatabase = nil
            if let current = activeDocumentID, removed.contains(current) {
                activeDocumentID = documents.last?.id
            }
        }
        if inspectedDatabase == name { clearInspection() }
        if let grid { Task { await grid.close() } }
        if let query { Task { await query.close() } }
    }

    func work(_ label: LocalizedStringResource, inspection: Bool = false, queryOnly: Bool = false,
              perform: @escaping @MainActor () async throws -> Void) {
        guard job == nil else { return }
        operation = label
        canCancelQuery = queryOnly
        failure = nil
        notice = nil
        let generation = generation
        job = Task {
            defer {
                if self.generation == generation {
                    job = nil
                    operation = nil
                    canCancelQuery = false
                    if connected, let name = requestedCatalog {
                        requestedCatalog = nil
                        if databases.contains(name) { chooseDatabase(name) }
                        else { didSelectCatalog?(nil) }
                    }
                }
            }
            do { try await perform() }
            catch {
                guard self.generation == generation else { return }
                let jdbcError = error as? JDBCError
                if isWorkbenchCancellation(error) && jdbcError?.isConnectionLost != true {
                    if queryOnly {
                        self.notice = WorkbenchLocalization.string("已取消查询。已提交到数据库的操作不会自动回滚。")
                    }
                    return
                }
                let message = jdbcError?.workbenchDescription() ?? error.localizedDescription
                if jdbcError?.isConnectionLost == true && self.connected {
                    self.disconnect()
                    self.failure = message
                    return
                }
                for (name, worker) in browseWorkers where await worker.closed {
                    guard self.generation == generation else { return }
                    releaseDatabase(name)
                }
                for (name, worker) in queryWorkers where await worker.closed {
                    guard self.generation == generation else { return }
                    queryWorkers.removeValue(forKey: name)
                }
                if let catalogWorker, await catalogWorker.closed {
                    guard self.generation == generation else { return }
                    self.catalogWorker = nil
                    self.databaseCursor = nil
                }
                if browseWorkers.isEmpty && catalogWorker == nil {
                    connected = false
                    databases = []
                    branches = [:]
                    expandedDatabases = []
                    activeDatabase = nil
                    sessionPassword = nil
                    sqliteAISource = nil
                    if let slot {
                        self.slot = nil
                        catalog?.setInUse(slot, false)
                        slots.release(slot)
                    }
                }
                if inspection && object != nil { detailFailure = message } else { failure = message }
            }
        }
    }
}
