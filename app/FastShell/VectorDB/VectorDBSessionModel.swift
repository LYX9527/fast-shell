import Foundation
import SwiftUI
import WorkbenchCore

@MainActor final class VectorDBWorkbenchModel: ObservableObject {
    private let store: VectorDBProfiles
    @Published private(set) var profiles: [VectorDBProfile] = []
    @Published private(set) var loadingFailure: String?
    @Published private(set) var isLoaded = false
    private var loaded = false

    init(store: VectorDBProfiles = VectorDBProfiles()) {
        self.store = store
    }

    func load() async {
        guard !loaded else { return }
        loaded = true
        do { profiles = try await store.load() }
        catch { loadingFailure = WorkbenchLocalization.string("无法读取已保存的向量数据库连接，未覆盖本地目录。") }
        isLoaded = true
    }

    func test(_ profile: VectorDBProfile, enteredSecret: String, savedProfile: VectorDBProfile? = nil) async throws {
        let source = savedProfile.flatMap { profile.sharesCredentialScope(with: $0) ? $0 : nil } ?? profile
        let secret = try await resolveSecret(source, entered: enteredSecret)
        let session = try await WorkbenchConnectorCatalog.require(VectorConnector.self).connect(.verify(profile), credential: secret)
        await session.close()
    }

    func save(_ profile: VectorDBProfile, secret: String?, removeSecret: Bool = false) async throws {
        do {
            profiles = try await store.save(profile, secret: secret, removeSecret: removeSecret)
            loadingFailure = nil
        } catch let error as VectorDBError { throw error }
        catch { throw VectorDBError(WorkbenchLocalization.string("无法保存向量数据库连接。请检查本地连接目录是否可写。")) }
    }

    func importConnections(_ additions: [VectorDBProfile]) async throws {
        guard !additions.isEmpty else { return }
        do {
            profiles = try await store.append(additions)
            loadingFailure = nil
        } catch let error as VectorDBError { throw error }
        catch { throw VectorDBError(WorkbenchLocalization.string("未能写入本机向量数据库连接。没有导入任何条目。")) }
    }

    func hasSecret(for profile: VectorDBProfile) async throws -> Bool {
        try await store.hasSecret(for: profile)
    }

    func savedSecret(for profile: VectorDBProfile) async throws -> String? {
        try await store.secret(for: profile)
    }

    func resolveSecret(_ profile: VectorDBProfile, entered: String) async throws -> String {
        if !entered.isEmpty { return entered }
        return try await savedSecret(for: profile) ?? ""
    }

    func remove(_ profile: VectorDBProfile) async {
        do { profiles = try await store.remove(profile); loadingFailure = nil }
        catch { loadingFailure = WorkbenchLocalization.string("未能删除向量数据库连接或其加密凭据。") }
    }

    func moveConnection(_ id: UUID, to groupID: UUID?) async throws {
        do { profiles = try await store.moveConnection(id, to: groupID); loadingFailure = nil }
        catch let error as VectorDBError { throw error }
        catch { throw VectorDBError(WorkbenchLocalization.string("未能移动向量数据库连接。请检查本地连接目录是否可写。")) }
    }

    func ungroup(_ id: UUID) async {
        do { profiles = try await store.ungroup(id) }
        catch { loadingFailure = WorkbenchLocalization.string("未能更新向量数据库连接的分组。连接仍显示在「未分组」。") }
    }
}

struct VectorCollectionDocument {
    let collection: String
    var request = VectorBrowseRequest()
    var result: VectorQueryResult?
    var previousOffsets: [Int] = []
    var previousCursors: [VectorPrimaryKey?] = []
    var pageIndex: Int = 1
    var selectedRows: [Int] = []
}

struct VectorSearchDocument {
    let number: Int
    var request = VectorSearchRequest()
    var result: VectorQueryResult?
    var selectedRows: [Int] = []
}

struct VectorDBDocument: Identifiable {
    enum Content {
        case collection(VectorCollectionDocument)
        case search(VectorSearchDocument)
    }

    let id = UUID()
    let database: String
    var content: Content

    var title: String { displayTitle(locale: nil) }

    func displayTitle(locale: Locale?) -> String {
        switch content {
        case let .collection(doc): return doc.collection
        case let .search(doc):
            let title: LocalizedStringResource = doc.request.collection.isEmpty
                ? "检索 \(doc.number)" : "检索 · \(doc.request.collection)"
            return locale.map { WorkbenchLocalization.string(title, locale: $0) } ?? WorkbenchLocalization.string(title)
        }
    }

    var icon: String {
        switch content {
        case .collection: "square.stack.3d.up"
        case .search: "sparkle.magnifyingglass"
        }
    }
}

/// Owns one vector database tab's connection, tree, documents, and inspector.
@MainActor final class VectorDBSessionModel: ObservableObject {
    @Published private(set) var profile: VectorDBProfile?
    @Published private(set) var connected = false
    @Published private(set) var databases: [String] = []
    @Published private(set) var collectionsByDatabase: [String: [String]] = [:]
    @Published private(set) var expandedDatabases: Set<String> = []
    @Published private(set) var activeDatabase: String?
    @Published private(set) var documents: [VectorDBDocument] = []
    @Published private(set) var activeDocumentID: UUID?
    @Published private(set) var inspectedCollection: VectorCollectionKey?
    @Published var collectionDetails: [VectorCollectionKey: VectorCollectionDetail] = [:]
    @Published private(set) var selectedEntity: VectorEntityRow?
    @Published private(set) var operation: LocalizedStringResource?
    @Published private(set) var failure: String?
    @Published var notice: String?

    private weak var catalog: VectorDBWorkbenchModel?
    private var client: VectorConnectorSession?
    private var searchNumber = 0
    private var job: Task<Void, Never>?
    private var generation = UUID()
    private let slots: WorkbenchConnectionSlots
    private var slot: UUID?
    private var retirement: Task<Void, Never>?
    private let documentLimit = 20

    init(slots: WorkbenchConnectionSlots) { self.slots = slots }

    var activeDocument: VectorDBDocument? { documents.first { $0.id == activeDocumentID } }
    var databaseTitle: String? { activeDocument?.database ?? activeDatabase }
    var inspectedDetail: VectorCollectionDetail? { inspectedCollection.flatMap { collectionDetails[$0] } }
    var canCreateSearch: Bool { connected && operation == nil && activeDatabase != nil }

    func select(_ profile: VectorDBProfile, catalog: VectorDBWorkbenchModel) {
        guard !connected, operation == nil else { return }
        self.catalog = catalog
        self.profile = profile
    }

    func open(enteredSecret: String = "") {
        guard let profile, let catalog, !connected, operation == nil else { return }
        let retirement = retirement
        work("正在连接向量库") {
            await retirement?.value
            try Task.checkCancellation()
            guard let slot = self.slots.acquire() else {
                throw VectorDBError(WorkbenchLocalization.string("最多可同时连接 10 个数据库。请先断开一个，再重试。"))
            }
            self.retirement = nil
            self.slot = slot
            let secret = try await catalog.resolveSecret(profile, entered: enteredSecret)
            try Task.checkCancellation()
            let next = try await WorkbenchConnectorCatalog.require(VectorConnector.self).connect(.browse(profile), credential: secret)
            do {
                try Task.checkCancellation()
                let initial = next.initial
                self.client = next
                self.databases = initial.databases
                self.activeDatabase = initial.databases.first
                if let first = initial.databases.first {
                    self.collectionsByDatabase[first] = initial.collections
                    self.expandedDatabases.insert(first)
                }
                self.connected = true
            } catch {
                await next.close()
                throw error
            }
        }
    }

    func reloadDatabases() {
        guard let client, connected, operation == nil else { return }
        work("正在刷新数据库") {
            let dbs = try await client.listObjects(.databases, after: nil).items
            try Task.checkCancellation()
            self.databases = dbs
            if let active = self.activeDatabase, dbs.contains(active) {
                let cols = try await client.listObjects(.collections(active), after: nil).items
                try Task.checkCancellation()
                self.collectionsByDatabase[active] = cols
            }
        }
    }

    func toggleDatabase(_ name: String) {
        guard operation == nil else { return }
        if expandedDatabases.remove(name) == nil {
            chooseDatabase(name)
        }
    }

    func chooseDatabase(_ name: String) {
        guard connected, operation == nil, databases.contains(name) else { return }
        if collectionsByDatabase[name] != nil {
            expandedDatabases.insert(name)
            activeDatabase = name
            return
        }
        guard let client else { return }
        work("正在读取 Collection") {
            let cols = try await client.listObjects(.collections(name), after: nil).items
            try Task.checkCancellation()
            self.collectionsByDatabase[name] = cols
            self.expandedDatabases.insert(name)
            self.activeDatabase = name
        }
    }

    func reloadCollections(in database: String) {
        guard let client, connected, operation == nil else { return }
        work("正在刷新 Collection") {
            let cols = try await client.listObjects(.collections(database), after: nil).items
            try Task.checkCancellation()
            self.collectionsByDatabase[database] = cols
            self.expandedDatabases.insert(database)
            self.activeDatabase = database
            if let key = self.inspectedCollection, key.database == database {
                if cols.contains(key.name) {
                    let detail = try await client.readDetail(.init(database: database, name: key.name))
                    try Task.checkCancellation()
                    self.collectionDetails[key] = detail
                } else {
                    self.inspectedCollection = nil
                    self.selectedEntity = nil
                }
            }
        }
    }

    func inspectCollection(_ name: String, in database: String, forceRefresh: Bool = false) {
        guard let client, connected, operation == nil else { return }
        let key = VectorCollectionKey(database: database, name: name)
        inspectedCollection = key
        selectedEntity = nil
        if !forceRefresh, collectionDetails[key] != nil { return }
        work("正在读取 Collection 元数据") {
            let detail = try await client.readDetail(.init(database: database, name: name))
            try Task.checkCancellation()
            self.collectionDetails[key] = detail
        }
    }

    func openCollection(_ name: String, in database: String) {
        guard connected, operation == nil else { return }
        if let existing = documents.first(where: { doc in
            guard doc.database == database, case let .collection(col) = doc.content else { return false }
            return col.collection == name
        }) {
            activateDocument(existing.id)
            return
        }
        guard documents.count < documentLimit else {
            failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
            return
        }
        let doc = VectorDBDocument(database: database, content: .collection(VectorCollectionDocument(collection: name)))
        documents.append(doc)
        activateDocument(doc.id)
    }

    func createSearch(in database: String? = nil, collection: String? = nil) {
        guard connected, operation == nil, let db = database ?? activeDatabase else { return }
        guard documents.count < documentLimit else {
            failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
            return
        }
        searchNumber += 1
        let targetCol = collection ?? collectionsByDatabase[db]?.first ?? ""
        let detail = targetCol.isEmpty ? nil : collectionDetails[VectorCollectionKey(database: db, name: targetCol)]
        var searchReq = VectorSearchRequest()
        searchReq.collection = targetCol
        searchReq.vectorField = detail?.vectorFields.first?.name ?? ""
        let doc = VectorDBDocument(database: db, content: .search(VectorSearchDocument(number: searchNumber, request: searchReq)))
        documents.append(doc)
        activateDocument(doc.id)
        if !targetCol.isEmpty && detail == nil {
            ensureDetailAndSyncSearch(documentID: doc.id, collection: targetCol, in: db)
        }
    }

    func activateDocument(_ id: UUID) {
        guard operation == nil, let doc = documents.first(where: { $0.id == id }) else { return }
        activeDocumentID = id
        activeDatabase = doc.database
        expandedDatabases.insert(doc.database)
        selectedEntity = nil
        failure = nil
        notice = nil
        switch doc.content {
        case let .collection(col):
            let key = VectorCollectionKey(database: doc.database, name: col.collection)
            inspectedCollection = key
            if col.result == nil {
                loadCollectionPage(documentID: id)
            } else if collectionDetails[key] == nil {
                inspectCollection(col.collection, in: doc.database)
            }
        case let .search(search):
            if !search.request.collection.isEmpty {
                let key = VectorCollectionKey(database: doc.database, name: search.request.collection)
                inspectedCollection = key
                if collectionDetails[key] == nil {
                    ensureDetailAndSyncSearch(documentID: id, collection: search.request.collection, in: doc.database)
                }
            }
        }
    }

    func closeDocument(_ id: UUID) {
        guard operation == nil, let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents.remove(at: index)
        guard activeDocumentID == id else { return }
        if let next = documents.indices.contains(index) ? documents[index] : documents.last {
            activateDocument(next.id)
        } else {
            activeDocumentID = nil
            selectedEntity = nil
        }
    }

    // MARK: - Browse & Search Actions

    func updateBrowseRequest(_ id: UUID, _ mutate: (inout VectorBrowseRequest) -> Void) {
        guard operation == nil, let doc = documents.first(where: { $0.id == id }),
              case var .collection(candidate) = doc.content else { return }
        mutate(&candidate.request)
        candidate.request.offset = 0
        candidate.request.cursor = nil
        candidate.previousOffsets = []
        candidate.previousCursors = []
        candidate.pageIndex = 1
        loadCollectionPage(doc, candidate: candidate)
    }

    func loadCollectionPage(documentID id: UUID) {
        guard operation == nil, let doc = documents.first(where: { $0.id == id }),
              case let .collection(current) = doc.content else { return }
        loadCollectionPage(doc, candidate: current)
    }

    private func loadCollectionPage(_ doc: VectorDBDocument, candidate: VectorCollectionDocument) {
        guard let client, connected, operation == nil else { return }
        let key = VectorCollectionKey(database: doc.database, name: candidate.collection)
        work("正在查询数据") {
            let detail: VectorCollectionDetail
            if let cached = self.collectionDetails[key] {
                detail = cached
            } else {
                detail = try await client.readDetail(.init(database: doc.database, name: candidate.collection))
                try Task.checkCancellation()
                self.collectionDetails[key] = detail
            }
            let result = try await client.executeQuery(.browse(collection: candidate.collection, database: doc.database, request: candidate.request, detail: detail))
            try Task.checkCancellation()
            var completed = candidate
            completed.result = result
            completed.selectedRows = []
            self.update(doc.id) { $0 = .collection(completed) }
            self.selectedEntity = nil
        }
    }

    func pageCollection(_ id: UUID, forward: Bool) {
        guard operation == nil, let doc = documents.first(where: { $0.id == id }),
              case var .collection(candidate) = doc.content, let result = candidate.result else { return }
        if forward {
            guard result.hasMore, !result.rows.isEmpty else { return }
            if let cursor = result.nextCursor, cursor == candidate.request.cursor { return }
            candidate.previousOffsets.append(candidate.request.offset)
            candidate.previousCursors.append(candidate.request.cursor)
            candidate.request.offset += result.rows.count
            candidate.request.cursor = result.nextCursor
            candidate.pageIndex += 1
        } else {
            guard let offset = candidate.previousOffsets.popLast() else { return }
            candidate.request.offset = offset
            candidate.request.cursor = candidate.previousCursors.removeLast()
            candidate.pageIndex -= 1
        }
        loadCollectionPage(doc, candidate: candidate)
    }

    func updateSearchRequest(_ id: UUID, _ mutate: (inout VectorSearchRequest) -> Void) {
        guard operation == nil else { return }
        var changedCollection: (String, String)?
        if let doc = documents.first(where: { $0.id == id }), case let .search(before) = doc.content {
            update(id) { content in
                guard case var .search(search) = content else { return }
                mutate(&search.request)
                if search.request.collection != before.request.collection {
                    search.result = nil
                    search.selectedRows = []
                    selectedEntity = nil
                    let key = VectorCollectionKey(database: doc.database, name: search.request.collection)
                    inspectedCollection = key
                    if let detail = collectionDetails[key] {
                        search.request.vectorField = detail.vectorFields.first?.name ?? ""
                    } else {
                        search.request.vectorField = ""
                        changedCollection = (doc.database, search.request.collection)
                    }
                }
                content = .search(search)
            }
        }
        if let (db, col) = changedCollection, !col.isEmpty {
            inspectedCollection = VectorCollectionKey(database: db, name: col)
            ensureDetailAndSyncSearch(documentID: id, collection: col, in: db)
        }
    }

    func runSearch(_ id: UUID) {
        guard let client, connected, operation == nil,
              let doc = documents.first(where: { $0.id == id }),
              case let .search(search) = doc.content else { return }
        let collection = search.request.collection
        guard !collection.isEmpty else { failure = WorkbenchLocalization.string("请先选择一个 Collection。"); return }
        let key = VectorCollectionKey(database: doc.database, name: collection)
        work("正在执行向量检索") {
            let detail: VectorCollectionDetail
            if let cached = self.collectionDetails[key] {
                detail = cached
            } else {
                detail = try await client.readDetail(.init(database: doc.database, name: collection))
                try Task.checkCancellation()
                self.collectionDetails[key] = detail
            }
            var req = search.request
            if req.vectorField.isEmpty, let firstVec = detail.vectorFields.first?.name {
                req.vectorField = firstVec
                self.update(id) { content in
                    guard case var .search(updated) = content else { return }
                    updated.request.vectorField = firstVec
                    content = .search(updated)
                }
            }
            let result = try await client.executeQuery(.search(database: doc.database, request: req, detail: detail))
            try Task.checkCancellation()
            self.update(id) { content in
                guard case var .search(updated) = content else { return }
                updated.result = result
                updated.selectedRows = []
                content = .search(updated)
            }
            self.inspectedCollection = key
            self.selectedEntity = nil
        }
    }

    func updateSelectedRows(_ rows: [Int], documentID id: UUID) {
        var entity: VectorEntityRow?
        update(id) { content in
            switch content {
            case var .collection(col):
                col.selectedRows = rows
                if let first = rows.first, let result = col.result, result.rows.indices.contains(first) {
                    entity = result.rows[first]
                }
                content = .collection(col)
            case var .search(search):
                search.selectedRows = rows
                if let first = rows.first, let result = search.result, result.rows.indices.contains(first) {
                    entity = result.rows[first]
                }
                content = .search(search)
            }
        }
        selectedEntity = entity
    }

    // MARK: - Collection & Entity Mutations

    func loadCollection(_ name: String, in database: String) {
        guard let client, connected, operation == nil else { return }
        work("正在加载 Collection 到内存") {
            _ = try await client.performOperation(.load(.init(database: database, name: name)))
            try Task.checkCancellation()
            let detail = try await client.readDetail(.init(database: database, name: name))
            try Task.checkCancellation()
            self.collectionDetails[VectorCollectionKey(database: database, name: name)] = detail
            self.notice = WorkbenchLocalization.string("已发送加载请求：\(name)。")
        }
    }

    func releaseCollection(_ name: String, in database: String) {
        guard let client, connected, operation == nil else { return }
        work("正在释放 Collection 内存") {
            _ = try await client.performOperation(.release(.init(database: database, name: name)))
            try Task.checkCancellation()
            let detail = try await client.readDetail(.init(database: database, name: name))
            try Task.checkCancellation()
            self.collectionDetails[VectorCollectionKey(database: database, name: name)] = detail
            self.notice = WorkbenchLocalization.string("已释放 Collection：\(name)。")
        }
    }

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        try await mutation("正在创建 Collection") { client, current in
            _ = try await client.performOperation(.create(request))
            try current()
            if let cols = try? await client.listObjects(.collections(request.database), after: nil).items {
                try current()
                self.collectionsByDatabase[request.database] = cols
                self.expandedDatabases.insert(request.database)
                self.activeDatabase = request.database
                self.notice = WorkbenchLocalization.string("已创建 Collection：\(request.collectionName)。")
            } else {
                try current()
                self.notice = WorkbenchLocalization.string("已创建 Collection：\(request.collectionName)。列表未能刷新，可手动重新读取。")
            }
        }
    }

    func dropCollection(_ name: String, in database: String) {
        guard let client, connected, operation == nil else { return }
        work("正在删除 Collection") {
            _ = try await client.performOperation(.drop(.init(database: database, name: name)))
            try Task.checkCancellation()
            let cols = try await client.listObjects(.collections(database), after: nil).items
            try Task.checkCancellation()
            self.collectionsByDatabase[database] = cols
            let key = VectorCollectionKey(database: database, name: name)
            self.collectionDetails.removeValue(forKey: key)
            if self.inspectedCollection == key {
                self.inspectedCollection = nil
                self.selectedEntity = nil
            }
            self.documents.removeAll { doc in
                guard doc.database == database, case let .collection(col) = doc.content else { return false }
                return col.collection == name
            }
            if let activeID = self.activeDocumentID, !self.documents.contains(where: { $0.id == activeID }) {
                self.activeDocumentID = self.documents.last?.id
            }
            self.notice = WorkbenchLocalization.string("已删除 Collection：\(name)。")
        }
    }

    func insertEntities(collection: String, in database: String, jsonText: String, refreshDocumentID: UUID?) async throws {
        let rows = try VectorInputParser.parseInsertJSON(jsonText)
        let detail = collectionDetails[VectorCollectionKey(database: database, name: collection)]
        try await mutation("正在写入记录") { client, current in
            guard let inserted = try await client.performOperation(.insert(.init(database: database, name: collection), rows: rows, detail: detail)) else {
                throw VectorDBError(WorkbenchLocalization.string("向量库未返回写入数量。"))
            }
            try current()
            self.notice = WorkbenchLocalization.string("已写入 \(inserted) 条记录。")
            if let id = refreshDocumentID,
               let doc = self.documents.first(where: { $0.id == id }), case let .collection(col) = doc.content {
                let refreshed = try? await client.executeQuery(.browse(collection: collection, database: database, request: col.request, detail: detail))
                try current()
                if let refreshed {
                    self.update(id) { content in
                        var updated = col
                        updated.result = refreshed
                        updated.selectedRows = []
                        content = .collection(updated)
                    }
                    self.selectedEntity = nil
                } else {
                    self.notice = WorkbenchLocalization.string("已写入 \(inserted) 条记录。列表未能刷新，可手动重新查询。")
                }
            }
        }
    }

    private func mutation(_ label: LocalizedStringResource,
                          perform: @MainActor (VectorConnectorSession, @MainActor () throws -> Void) async throws -> Void) async throws {
        guard let client, connected, operation == nil else { throw VectorDBError(WorkbenchLocalization.string("向量数据库未连接或正忙。")) }
        let expected = generation
        operation = label
        failure = nil
        notice = nil
        defer { if generation == expected { operation = nil } }
        try await perform(client) {
            try Task.checkCancellation()
            guard self.generation == expected else { throw CancellationError() }
        }
    }

    func deleteSelectedRows(in documentID: UUID) {
        guard let client, connected, operation == nil,
              let doc = documents.first(where: { $0.id == documentID }),
              case let .collection(col) = doc.content,
              let result = col.result else { return }
        let key = VectorCollectionKey(database: doc.database, name: col.collection)
        let pks = col.selectedRows.compactMap { idx -> VectorPrimaryKey? in
            result.rows.indices.contains(idx) ? result.rows[idx].primaryKeyValue : nil
        }
        guard !pks.isEmpty, pks.count == col.selectedRows.count else {
            failure = WorkbenchLocalization.string("部分选中行缺少主键值，未删除任何记录。")
            return
        }
        work("正在删除选中记录") {
            guard let deleted = try await client.performOperation(.delete(key, primaryKeys: pks, detail: self.collectionDetails[key])) else {
                throw VectorDBError(WorkbenchLocalization.string("向量库未返回删除数量。"))
            }
            try Task.checkCancellation()
            let detail = try? await client.readDetail(.init(database: doc.database, name: col.collection))
            try Task.checkCancellation()
            if let detail { self.collectionDetails[key] = detail }
            let refreshed = try await client.executeQuery(.browse(collection: col.collection, database: doc.database, request: col.request, detail: detail ?? self.collectionDetails[key]))
            try Task.checkCancellation()
            self.update(documentID) { content in
                guard case var .collection(updated) = content else { return }
                updated.result = refreshed
                updated.selectedRows = []
                content = .collection(updated)
            }
            self.selectedEntity = nil
            self.notice = deleted > 0 ? WorkbenchLocalization.string("已删除 \(deleted) 条记录。") : WorkbenchLocalization.string("已提交删除请求（\(pks.count) 条）。")
        }
    }

    // MARK: - Lifecycle

    func disconnect() {
        generation = UUID()
        let pending = job
        pending?.cancel()
        job = nil
        operation = nil
        connected = false
        databases = []
        collectionsByDatabase = [:]
        expandedDatabases = []
        activeDatabase = nil
        documents = []
        activeDocumentID = nil
        inspectedCollection = nil
        collectionDetails = [:]
        selectedEntity = nil
        searchNumber = 0
        failure = nil
        notice = nil
        let active = client
        client = nil
        if let slot {
            self.slot = nil
            retirement = Task { [slots] in
                await active?.close()
                await pending?.value
                slots.release(slot)
            }
        }
    }

    func cancel() {
        disconnect()
        failure = WorkbenchLocalization.string("已取消并关闭向量库连接。")
    }

    func close() {
        disconnect()
        profile = nil
    }

    // MARK: - Private Helpers

    private func ensureDetailAndSyncSearch(documentID: UUID, collection: String, in database: String) {
        guard let client, connected, operation == nil else { return }
        let key = VectorCollectionKey(database: database, name: collection)
        work("正在读取 Collection 元数据") {
            let detail = try await client.readDetail(.init(database: database, name: collection))
            try Task.checkCancellation()
            self.collectionDetails[key] = detail
            if let firstVec = detail.vectorFields.first?.name {
                self.update(documentID) { content in
                    guard case var .search(search) = content, search.request.collection == collection,
                          search.request.vectorField.isEmpty else { return }
                    search.request.vectorField = firstVec
                    content = .search(search)
                }
            }
        }
    }

    var activeClient: VectorConnectorSession? { client }

    func presentDirectSearchResult(database: String, request: VectorSearchRequest, result: VectorQueryResult) {
        if let activeID = activeDocumentID,
           let activeDoc = documents.first(where: { $0.id == activeID && $0.database == database }),
           case .search = activeDoc.content {
            update(activeID) { content in
                guard case var .search(updated) = content else { return }
                updated.request = request
                updated.result = result
                updated.selectedRows = []
                content = .search(updated)
            }
            selectedEntity = nil
            return
        }
        guard documents.count < documentLimit else {
            failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
            return
        }
        searchNumber += 1
        var searchDoc = VectorSearchDocument(number: searchNumber, request: request)
        searchDoc.result = result
        let doc = VectorDBDocument(database: database, content: .search(searchDoc))
        documents.append(doc)
        activeDocumentID = doc.id
        activeDatabase = database
        inspectedCollection = VectorCollectionKey(database: database, name: request.collection)
        selectedEntity = nil
    }

    func update(_ id: UUID, _ mutate: (inout VectorDBDocument.Content) -> Void) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        mutate(&documents[index].content)
    }

    func work(_ label: LocalizedStringResource, perform: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        operation = label
        failure = nil
        notice = nil
        let generation = generation
        job = Task {
            defer {
                if self.generation == generation {
                    if !connected, let slot {
                        self.slot = nil
                        slots.release(slot)
                    }
                    job = nil
                    operation = nil
                }
            }
            do { try await perform() }
            catch is CancellationError { return }
            catch {
                guard self.generation == generation else { return }
                failure = (error as? LocalizedError)?.errorDescription ?? WorkbenchLocalization.string("向量库操作未完成。")
            }
        }
    }
}
