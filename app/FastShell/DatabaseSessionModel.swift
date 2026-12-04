import Foundation
import SwiftUI

struct DatabaseObjectKey: Hashable, Sendable {
    let catalog: String
    let schema: String
    let name: String
    let type: String

    init(_ object: JDBCObject) {
        (catalog, schema, name, type) = (object.catalog, object.schema, object.name, object.type)
    }
}

struct DatabaseTreeBranch {
    let items: [JDBCObject]
    let limited: Bool
}

struct DatabaseTableDocument {
    let object: DatabaseObjectKey
    var page: JDBCTablePage?
    var request = JDBCTableRequest()
    var previousOffsets: [Int] = []
}

struct DatabaseQueryDocument {
    let number: Int
    var sql = ""
    var executedSQL: String?
    var result: JDBCResult?
}

struct DatabaseDocument: Identifiable {
    enum Content {
        case table(DatabaseTableDocument)
        case query(DatabaseQueryDocument)
    }

    let id = UUID()
    let database: String
    var content: Content

    var title: String {
        switch content {
        case let .table(table): table.object.name
        case let .query(query): "查询 \(query.number)"
        }
    }

    var icon: String {
        switch content {
        case let .table(table): table.object.type.contains("VIEW") ? "eye" : "tablecells"
        case .query: "chevron.left.forwardslash.chevron.right"
        }
    }
}

struct DatabaseEditDraft: Identifiable, Equatable {
    let id = UUID()
    let document: UUID
    let snapshot: UInt32
    let row: Int
    let column: Int
    let field: String
    let original: String?
    var value: String
    var isNull: Bool
    var needsRefresh = false
    let canWrite: Bool
    var replacement: String? { isNull ? nil : value }
    // Swift String equality treats canonically equivalent Unicode as equal; a database value may not.
    var hasChanges: Bool {
        switch (original, replacement) {
        case (nil, nil): false
        case let (old?, new?): !old.utf8.elementsEqual(new.utf8)
        default: true
        }
    }
}

enum DatabaseInsertMode: String, Hashable {
    case databaseDefault, value, null

    var title: String {
        switch self {
        case .databaseDefault: "默认值"
        case .value: "输入值"
        case .null: "NULL"
        }
    }
}

struct DatabaseInsertField {
    var mode: DatabaseInsertMode
    var value = ""
}

struct DatabaseRowDraft: Identifiable {
    enum Action {
        case insert([DatabaseInsertField])
        case delete(snapshot: UInt32, rows: [Int])
    }

    let id = UUID()
    let document: UUID
    var action: Action
    var statement: String?
    var needsRefresh = false
}

/// A window owns its connection tree and documents. Each open database gets a dedicated
/// browsing worker; handwritten SQL gets a separate worker so its transaction state cannot
/// be committed or rolled back by a grid edit.
@MainActor final class DatabaseSessionModel: ObservableObject {
    @Published private(set) var profile: JDBCProfile?
    @Published private(set) var connected = false
    @Published private(set) var databases: [String] = []
    @Published private(set) var databasesLimited = false
    @Published private(set) var branches: [String: DatabaseTreeBranch] = [:]
    @Published private(set) var expandedDatabases: Set<String> = []
    @Published private(set) var activeDatabase: String?
    @Published private(set) var documents: [DatabaseDocument] = []
    @Published private(set) var activeDocumentID: UUID?
    @Published private(set) var object: JDBCObject?
    @Published private(set) var inspectedDatabase: String?
    @Published private(set) var columns: JDBCResult?
    @Published private(set) var definition: JDBCDDL?
    @Published private(set) var detailFailure: String?
    @Published private(set) var editDraft: DatabaseEditDraft?
    @Published private(set) var rowDraft: DatabaseRowDraft?
    @Published private(set) var operation: String?
    @Published private(set) var failure: String?
    @Published private(set) var notice: String?

    private weak var catalog: DatabaseWorkbenchModel?
    private var catalogWorker: JDBCSession?
    private var browseWorkers: [String: JDBCSession] = [:]
    private var queryWorkers: [String: JDBCSession] = [:]
    private var sessionPassword: String?
    private var queryNumber = 0
    private var job: Task<Void, Never>?
    private var generation = UUID()
    private let useID = UUID()
    private let branchLimit = 6
    private let documentLimit = 20
    private var completionFields: [String: [DatabaseObjectKey: [String]]] = [:]
    private var metadataEpochs: [String: UUID] = [:]

    var hasWriteDraft: Bool { editDraft != nil || rowDraft != nil }
    var activeDocument: DatabaseDocument? { documents.first { $0.id == activeDocumentID } }
    var databaseTitle: String? { (activeDocument?.database ?? activeDatabase).map(databaseLabel) }
    var canCreateQuery: Bool { connected && job == nil && activeDatabase != nil }

    func databaseLabel(_ name: String) -> String {
        profile?.engine == .sqlite ? URL(fileURLWithPath: name).lastPathComponent : name
    }

    func select(_ profile: JDBCProfile, catalog: DatabaseWorkbenchModel) {
        if self.profile == profile && (connected || operation != nil) { return }
        disconnect()
        self.catalog = catalog
        self.profile = profile
        if catalog.ready(profile.engine) { open() }
    }

    func open(enteredPassword: String = "") {
        guard let profile, let catalog, !connected, job == nil else { return }
        catalog.setInUse(useID, true)
        work("正在连接") {
            let next = try await catalog.makeWorker(for: profile)
            let password = try await catalog.resolvePassword(profile, entered: enteredPassword)
            do {
                try await next.connect(profile, password: password)
                if profile.isServer {
                    let (names, limited) = try await next.databases()
                    try Task.checkCancellation()
                    self.catalogWorker = next
                    (self.databases, self.databasesLimited) = (names, limited)
                } else {
                    let (items, limited) = try await next.objects()
                    try Task.checkCancellation()
                    let name = profile.database
                    self.databases = [name]
                    self.browseWorkers[name] = next
                    self.branches[name] = DatabaseTreeBranch(items: items, limited: limited)
                    self.activeDatabase = name
                    self.expandedDatabases.insert(name)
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
            let (names, limited) = try await worker.databases()
            try Task.checkCancellation()
            let openButUnlisted = self.databases.filter { self.branches[$0] != nil && !names.contains($0) }
            (self.databases, self.databasesLimited) = (names + openButUnlisted, limited)
        }
    }

    func toggleDatabase(_ name: String) {
        guard job == nil, !hasWriteDraft else { return }
        if expandedDatabases.remove(name) == nil { chooseDatabase(name) }
    }

    func chooseDatabase(_ name: String) {
        guard connected, job == nil, !hasWriteDraft, databases.contains(name) else { return }
        if branches[name] != nil {
            expandedDatabases.insert(name)
            if activeDocument?.database != name { activeDocumentID = nil; clearInspection() }
            activeDatabase = name
            return
        }
        guard browseWorkers.count < branchLimit else {
            failure = "最多同时打开 \(branchLimit) 个数据库。可右键关闭不使用的库。"
            return
        }
        work("正在打开数据库") {
            let next = try await self.connect(to: name)
            do {
                let (items, limited) = try await next.objects()
                try Task.checkCancellation()
                self.browseWorkers[name] = next
                self.branches[name] = DatabaseTreeBranch(items: items, limited: limited)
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
        guard let worker = browseWorkers[name], !hasWriteDraft else { return }
        work("正在刷新对象") {
            self.invalidateCompletion(in: name)
            let (items, limited) = try await worker.objects()
            try Task.checkCancellation()
            self.branches[name] = DatabaseTreeBranch(items: items, limited: limited)
            self.invalidatePages(in: name, resetRules: true)
            if self.inspectedDatabase == name { self.clearInspection() }
            if let document = self.activeDocument, document.database == name, case let .table(table) = document.content {
                try await self.readPage(document.id, database: name, table: table)
            }
        }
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

    func completionRevision(in database: String) -> UUID? { metadataEpochs[database] }

    func sqlColumns(for object: JDBCObject, in database: String) async -> [String] {
        let key = DatabaseObjectKey(object)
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

    private func invalidateCompletion(in database: String) {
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

    /// Use a fresh worker so this operation cannot commit or roll back a handwritten SQL tab.
    func applySchema(_ schema: DatabaseSchema, column: DatabaseSchema.Column) {
        let name = schema.database
        guard connected, job == nil, !hasWriteDraft, let object, let browse = browseWorkers[name],
              inspectedDatabase == name, object.name == schema.table,
              (schema.dialect == .mysql ? (object.catalog.isEmpty ? name : object.catalog) : object.schema) == schema.namespace,
              let definition, !definition.truncated, schema.matches(definition.text),
              let statements = schema.statements(for: column) else { return }
        let key = DatabaseObjectKey(object)
        work("正在变更表结构") {
            let executor = try await self.connect(to: name)
            var submitted = false
            var stale = false
            do {
                if schema.dialect == .postgres {
                    _ = try await executor.query("BEGIN")
                    _ = try await executor.query("LOCK TABLE \(schema.relation) IN ACCESS EXCLUSIVE MODE")
                } else {
                    // Non-strict MySQL can silently truncate data when changing a column type.
                    _ = try await executor.query("""
                        SET SESSION sql_mode = IF(FIND_IN_SET('STRICT_ALL_TABLES', @@SESSION.sql_mode) > 0,
                            @@SESSION.sql_mode, CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'STRICT_ALL_TABLES'))
                        """)
                    do { _ = try await executor.query("LOCK TABLES \(schema.relation) WRITE") }
                    catch { throw JDBCError("无法锁定目标表。结构编辑需要 LOCK TABLES 权限，请核对权限和连接状态。") }
                }
                let (objects, _) = try await executor.objects()
                guard let live = objects.first(where: { DatabaseObjectKey($0) == key }) else {
                    throw JDBCError("目标表已不可用，请刷新对象后重试。")
                }
                let current = try await executor.definition(of: live.id)
                guard !current.truncated, schema.matches(current.text) else {
                    stale = true
                    throw JDBCError("表结构已变化。请在左侧刷新对象，再重新编辑字段。")
                }
                if schema.dialect == .postgres, let original = schema.original,
                   !original.comment.utf8.elementsEqual(column.comment.utf8) {
                    let fields = try await executor.columns(of: live.id)
                    let row = fields.rows.first { $0.first?.value.utf8.elementsEqual(original.name.utf8) == true }
                    guard let row, row.count > 4, row[4].kind != .oversized,
                          row[4].value.utf8.elementsEqual(original.comment.utf8) else {
                        stale = true
                        throw JDBCError("字段备注已变化。请刷新对象后重新编辑。")
                    }
                }
                try Task.checkCancellation()
                submitted = true
                for sql in statements { _ = try await executor.query(sql) }
                if schema.dialect == .postgres { _ = try await executor.query("COMMIT") }
            } catch {
                await executor.close() // An uncommitted PostgreSQL transaction rolls back on close.
                try Task.checkCancellation()
                if submitted || stale {
                    self.clearInspection()
                    self.invalidateCompletion(in: name)
                    self.invalidatePages(in: name, resetRules: true)
                }
                if submitted {
                    let detail = (error as? JDBCError)?.localizedDescription ?? "执行失败。"
                    throw JDBCError("未能确认表结构变更，请刷新后核对，不要直接重试。\(detail)")
                }
                throw error
            }
            await executor.close()
            try Task.checkCancellation()
            self.invalidateCompletion(in: name)
            self.invalidatePages(in: name, resetRules: true)
            self.clearInspection()
            self.notice = "表结构已更新。"
            do {
                let (items, limited) = try await browse.objects()
                try Task.checkCancellation()
                self.branches[name] = DatabaseTreeBranch(items: items, limited: limited)
                if let live = self.liveObject(key, in: name) { try await self.inspect(live, in: name, using: browse) }
                if let document = self.activeDocument, document.database == name, case let .table(table) = document.content {
                    try await self.readPage(document.id, database: name, table: table)
                }
            } catch {
                try Task.checkCancellation()
                self.failure = "表结构已更新，但读取新结构或数据失败。请刷新对象。"
            }
        }
    }

    func openTable(_ item: JDBCObject, in name: String) {
        guard branches[name]?.items.contains(item) == true, job == nil, !hasWriteDraft else { return }
        let key = DatabaseObjectKey(item)
        if let existing = documents.first(where: { document in
            guard document.database == name, case let .table(table) = document.content else { return false }
            return table.object == key
        }) {
            activateDocument(existing.id)
            return
        }
        guard documents.count < documentLimit else { failure = "请先关闭一个标签（最多 \(documentLimit) 个）。"; return }
        let document = DatabaseDocument(database: name, content: .table(DatabaseTableDocument(object: key)))
        documents.append(document)
        activateDocument(document.id)
    }

    func createQuery(in database: String? = nil) {
        guard job == nil, !hasWriteDraft, let name = database ?? activeDatabase, branches[name] != nil else { return }
        guard documents.count < documentLimit else { failure = "请先关闭一个标签（最多 \(documentLimit) 个）。"; return }
        queryNumber += 1
        let document = DatabaseDocument(database: name, content: .query(DatabaseQueryDocument(number: queryNumber)))
        documents.append(document)
        activateDocument(document.id)
    }

    func activateDocument(_ id: UUID) {
        guard job == nil, !hasWriteDraft, let document = documents.first(where: { $0.id == id }) else { return }
        activeDocumentID = id
        activeDatabase = document.database
        expandedDatabases.insert(document.database)
        failure = nil
        notice = nil
        switch document.content {
        case .query: clearInspection()
        case let .table(table):
            guard let item = liveObject(table.object, in: document.database), let worker = browseWorkers[document.database] else {
                failure = "该对象不再可用。请在左侧刷新后重新打开。"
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
        guard job == nil, !hasWriteDraft, let index = documents.firstIndex(where: { $0.id == id }) else { return }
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

    func run(_ sql: String, document id: UUID) {
        guard let document = documents.first(where: { $0.id == id }), case .query = document.content,
              !hasWriteDraft else { return }
        work("正在执行 SQL") {
            let name = document.database
            let worker: JDBCSession
            if let existing = self.queryWorkers[name] { worker = existing }
            else {
                worker = try await self.connect(to: name)
                try Task.checkCancellation()
                self.queryWorkers[name] = worker
            }
            let result = try await worker.query(sql)
            try Task.checkCancellation()
            self.update(id) { content in
                guard case var .query(query) = content else { return }
                query.executedSQL = sql
                query.result = result
                content = .query(query)
            }
        }
    }

    func refreshTable(_ id: UUID) { changeTable(id) { _ in } }

    func applyRules(_ options: JDBCTableRequest, document id: UUID) {
        changeTable(id) { table in
            table.request = options
            table.request.offset = 0
            table.previousOffsets = []
        }
    }

    func sortTable(_ id: UUID, column: Int) {
        changeTable(id) { table in
            if let first = table.request.sorts.first, first.column == column {
                table.request.sorts = first.ascending ? [JDBCSort(column: column, ascending: false)] : []
            } else { table.request.sorts = [JDBCSort(column: column)] }
            table.request.offset = 0
            table.previousOffsets = []
        }
    }

    func pageTable(_ id: UUID, forward: Bool) {
        guard let document = documents.first(where: { $0.id == id }), case let .table(table) = document.content,
              let page = table.page else { return }
        if forward {
            let nextOffset = table.request.offset + page.result.rows.count
            guard page.result.truncated, nextOffset > table.request.offset, nextOffset <= 1_000_000 else { return }
            changeTable(id) { table in
                table.previousOffsets.append(table.request.offset)
                table.request.offset = nextOffset
            }
        } else if !table.previousOffsets.isEmpty {
            changeTable(id) { table in
                table.request.offset = table.previousOffsets.removeLast()
            }
        }
    }

    func beginEdit(_ id: UUID, row: Int, column: Int) {
        guard job == nil, !hasWriteDraft,
              let document = documents.first(where: { $0.id == id }), case let .table(table) = document.content,
              let page = table.page, page.result.rows.indices.contains(row), page.result.columns.indices.contains(column),
              page.result.rows[row].indices.contains(column) else { return }
        let cell = page.result.rows[row][column]
        let old = cell.kind == .null ? nil : cell.kind == .blob ? "0x" + cell.value : cell.value
        editDraft = DatabaseEditDraft(document: id, snapshot: page.snapshot, row: row, column: column,
                                     field: page.result.columns[column], original: old, value: old ?? "", isNull: old == nil,
                                     canWrite: page.canEdit(row: row, column: column) && cell.kind != .blob && cell.kind != .oversized)
        failure = cell.kind == .oversized ? "原值超过读取上限，未载入编辑格。" : nil
        notice = nil
    }

    func updateEdit(_ draft: DatabaseEditDraft) {
        guard editDraft?.id == draft.id, job == nil else { return }
        editDraft = draft
        if !draft.needsRefresh { failure = nil }
    }

    func cancelEdit() {
        guard job == nil else { return }
        let refresh = editDraft.flatMap { $0.needsRefresh ? $0.document : nil }
        editDraft = nil
        failure = nil
        if let refresh { refreshTable(refresh) }
    }

    func saveEdit() {
        guard job == nil, let draft = editDraft else { return }
        guard draft.hasChanges else { cancelEdit(); return }
        guard !draft.needsRefresh else {
            failure = "请先复制修改，按 Esc 刷新，再编辑后保存。"
            return
        }
        guard draft.canWrite,
              let document = documents.first(where: { $0.id == draft.document }), case let .table(table) = document.content,
              let worker = browseWorkers[document.database] else {
            failure = "未写入数据库：无法确认可更新的原始行。可以复制编辑后的值。"
            return
        }
        work("正在保存单元格") {
            do {
                try await worker.applyEdit(snapshot: draft.snapshot, row: draft.row, column: draft.column, value: draft.replacement)
                try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                if (error as? JDBCError)?.requiresEditRefresh == true, self.editDraft?.id == draft.id {
                    var retained = draft
                    retained.needsRefresh = true
                    self.editDraft = retained
                }
                throw error
            }
            self.editDraft = nil
            self.notice = "已更新 1 行。"
            do {
                try await self.readPage(document.id, database: document.database, table: table)
                self.invalidatePages(in: document.database, except: document.id)
            } catch {
                self.invalidatePages(in: document.database)
                throw error
            }
        }
    }

    func beginInsert(_ id: UUID) {
        guard job == nil, !hasWriteDraft, let table = activeTable(id),
              let page = table.page, !page.insertColumns.isEmpty else { return }
        let fields = page.insertColumns.map { DatabaseInsertField(mode: $0.contains(.omittable) ? .databaseDefault : .value) }
        rowDraft = DatabaseRowDraft(document: id, action: .insert(fields))
        failure = nil
        notice = nil
    }

    func beginDelete(_ id: UUID, rows: [Int]) {
        guard job == nil, !hasWriteDraft, let table = activeTable(id),
              let page = table.page, page.canDelete(rows: rows) else { return }
        rowDraft = DatabaseRowDraft(document: id, action: .delete(snapshot: page.snapshot, rows: rows.sorted()))
        reviewRows()
    }

    func updateInsertField(_ id: UUID, column: Int, mode: DatabaseInsertMode? = nil, value: String? = nil) {
        guard job == nil, var draft = rowDraft, draft.id == id, !draft.needsRefresh,
              case var .insert(fields) = draft.action, fields.indices.contains(column) else { return }
        if let mode { fields[column].mode = mode }
        if let value { fields[column].value = value }
        draft.action = .insert(fields)
        draft.statement = nil
        rowDraft = draft
        failure = nil
    }

    func cancelRows(refresh: Bool = false) {
        guard job == nil, let draft = rowDraft else { return }
        rowDraft = nil
        failure = nil
        if refresh || draft.needsRefresh { refreshTable(draft.document) }
    }

    func reviewRows() { executeRows(apply: false) }
    func confirmRows() { executeRows(apply: true) }

    private func activeTable(_ id: UUID) -> DatabaseTableDocument? {
        guard let document = activeDocument, document.id == id, case let .table(table) = document.content else { return nil }
        return table
    }

    private func executeRows(apply: Bool) {
        guard job == nil, let draft = rowDraft, !draft.needsRefresh,
              apply == (draft.statement != nil), let document = activeDocument,
              let table = activeTable(draft.document), let item = liveObject(table.object, in: document.database),
              let worker = browseWorkers[document.database] else { return }
        if apply { rowDraft?.statement = nil } // Never offer the same write again after an uncertain result.
        work(apply ? "正在提交行操作" : "正在核对行操作") {
            let statement: String?
            let confirmation: String
            let deleting: Bool
            do {
                switch draft.action {
                case let .insert(fields):
                    let values = fields.enumerated().compactMap { index, field -> JDBCInsertValue? in
                        guard field.mode != .databaseDefault else { return nil }
                        return JDBCInsertValue(column: index, value: field.mode == .null ? nil : field.value)
                    }
                    if apply {
                        try await worker.applyInsert(object: item.id, values: values)
                        statement = nil
                    } else { statement = try await worker.planInsert(object: item.id, values: values) }
                    confirmation = "已新增 1 行。"
                    deleting = false
                case let .delete(snapshot, rows):
                    if apply {
                        try await worker.applyDelete(snapshot: snapshot, rows: rows)
                        statement = nil
                    } else { statement = try await worker.planDelete(snapshot: snapshot, rows: rows) }
                    confirmation = "已删除 \(rows.count) 行。"
                    deleting = true
                }
                try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                if apply || (error as? JDBCError)?.requiresEditRefresh == true { self.rowDraft?.needsRefresh = true }
                throw error
            }
            if apply {
                self.rowDraft = nil
                self.invalidatePages(in: document.database)
                self.notice = confirmation
                try await self.readPage(document.id, database: document.database, table: table)
                if deleting, table.request.offset > 0, self.activeTable(document.id)?.page?.result.rows.isEmpty == true {
                    var first = table
                    first.request.offset = 0
                    first.previousOffsets = []
                    try await self.readPage(document.id, database: document.database, table: first)
                }
            } else {
                self.rowDraft?.statement = statement
            }
        }
    }

    func disconnect() {
        generation = UUID()
        job?.cancel()
        job = nil
        operation = nil
        connected = false
        databases = []
        databasesLimited = false
        branches = [:]
        expandedDatabases = []
        activeDatabase = nil
        activeDocumentID = nil
        documents = []
        queryNumber = 0
        sessionPassword = nil
        failure = nil
        notice = nil
        editDraft = nil
        rowDraft = nil
        completionFields = [:]
        metadataEpochs = [:]
        clearInspection()
        let workers = Array(browseWorkers.values) + Array(queryWorkers.values) + [catalogWorker].compactMap { $0 }
        catalogWorker = nil
        browseWorkers = [:]
        queryWorkers = [:]
        catalog?.setInUse(useID, false)
        for worker in workers { Task { await worker.close() } }
    }

    func cancel() {
        disconnect()
        failure = "已取消并关闭连接。已提交到数据库的操作不会自动回滚。"
    }

    func close() { disconnect(); profile = nil }

    private func connect(to database: String) async throws -> JDBCSession {
        guard let profile, let catalog, let password = sessionPassword else { throw JDBCError("数据库连接已关闭。") }
        let target = profile.isServer ? profile.using(database: database) : profile
        let next = try await catalog.makeWorker(for: target)
        do {
            try await next.connect(target, password: password)
            try Task.checkCancellation()
            return next
        } catch {
            await next.close()
            throw error
        }
    }

    private func liveObject(_ key: DatabaseObjectKey, in database: String) -> JDBCObject? {
        branches[database]?.items.first { DatabaseObjectKey($0) == key }
    }

    private func clearInspection() {
        object = nil
        inspectedDatabase = nil
        columns = nil
        definition = nil
        detailFailure = nil
    }

    private func inspect(_ item: JDBCObject, in name: String, using worker: JDBCSession) async throws {
        clearInspection()
        object = item
        inspectedDatabase = name
        let fields = try await worker.columns(of: item.id)
        try Task.checkCancellation()
        columns = fields
    }

    private func readPage(_ id: UUID, database: String, table: DatabaseTableDocument) async throws {
        guard let worker = browseWorkers[database], let item = liveObject(table.object, in: database) else {
            throw JDBCError("该表或视图不再可用。请刷新左侧对象树。")
        }
        let page = try await worker.browse(item.id, table.request)
        try Task.checkCancellation()
        var replacement = table
        replacement.page = page
        update(id) { $0 = .table(replacement) }
    }

    private func changeTable(_ id: UUID, change: (inout DatabaseTableDocument) -> Void) {
        guard job == nil, !hasWriteDraft, let document = documents.first(where: { $0.id == id }),
              case var .table(table) = document.content else { return }
        change(&table)
        work("正在读取数据") {
            try await self.readPage(id, database: document.database, table: table)
        }
    }

    private func update(_ id: UUID, _ updateContent: (inout DatabaseDocument.Content) -> Void) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        updateContent(&documents[index].content)
    }

    private func invalidatePages(in name: String, resetRules: Bool = false, except preserved: UUID? = nil) {
        for document in documents where document.database == name && document.id != preserved {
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
        let removed = Set(documents.filter { $0.database == name }.map(\.id))
        if let draft = rowDraft, removed.contains(draft.document) { rowDraft = nil }
        if let draft = editDraft, removed.contains(draft.document) { editDraft = nil }
        documents.removeAll { $0.database == name }
        if activeDatabase == name { activeDatabase = nil; activeDocumentID = nil }
        if inspectedDatabase == name { clearInspection() }
        if let grid { Task { await grid.close() } }
        if let query { Task { await query.close() } }
    }

    private func work(_ label: String, inspection: Bool = false, perform: @escaping @MainActor () async throws -> Void) {
        guard job == nil else { return }
        operation = label
        failure = nil
        notice = nil
        let generation = generation
        job = Task {
            defer { if self.generation == generation { job = nil; operation = nil } }
            do { try await perform() }
            catch {
                guard self.generation == generation else { return }
                let message = (error as? JDBCError)?.localizedDescription ?? "数据库操作未完成。"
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
                }
                if browseWorkers.isEmpty && catalogWorker == nil {
                    connected = false
                    sessionPassword = nil
                    catalog?.setInUse(useID, false)
                }
                if inspection && object != nil { detailFailure = message } else { failure = message }
            }
        }
    }
}
