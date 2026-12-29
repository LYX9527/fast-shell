import AppKit
import Foundation
import WorkbenchConnectors
import WorkbenchCore

extension DatabaseSessionModel {
    var effectiveEnvironmentTier: EnvironmentTier? {
        guard let profile else { return nil }
        return EnvironmentContextStore.shared.effectiveTier(
            connectionID: profile.id,
            groupID: profile.groupID
        )
    }

    var isClientReadOnlyLocked: Bool {
        clientReadOnlyLock || (profile?.engine == .sqlite && !sqliteReadWrite)
    }

    func toggleClientReadOnlyLock() {
        if profile?.engine == .sqlite && !sqliteReadWrite && clientReadOnlyLock == false {
            toggleSQLiteReadWrite()
            return
        }
        clientReadOnlyLock.toggle()
        notice = WorkbenchLocalization.string(
            clientReadOnlyLock
                ? "已开启客户端只读安全锁，所有编辑、导入与非查询 SQL 已被拦截。"
                : "已解除客户端只读安全锁，请谨慎执行写入与 DDL。"
        )
    }

    @discardableResult
    func confirmProdMutationIfNeeded(actionDescription: String, sql: String? = nil) -> Bool {
        guard effectiveEnvironmentTier == .prod else { return true }
        let sqlHazard = sql.flatMap { ProductionSafetyGuard.classifySQL($0) }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = WorkbenchLocalization.string("PROD 生产环境写入安全确认")
        if let sqlHazard {
            alert.informativeText = "\(sqlHazard)\n\n\(actionDescription)"
        } else {
            alert.informativeText = WorkbenchLocalization.string("当前连接已标记为 PROD 生产环境，即将执行：\(actionDescription)。是否确认继续？")
        }
        alert.addButton(withTitle: WorkbenchLocalization.string("确认在 PROD 执行"))
        alert.addButton(withTitle: WorkbenchLocalization.string("取消"))
        alert.buttons.first?.hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }

    func checkWritableOrFail() -> Bool {
        if isClientReadOnlyLocked {
            failure = WorkbenchLocalization.string("当前连接已开启只读安全锁，写入操作已被拦截。如需修改，请先在顶部工具栏解锁只读锁。")
            return false
        }
        return true
    }

    // MARK: - Multi-Statement SQL, Load More 1000 Rows, & Manual Transactions

    func applyQueryResultInlineUpdates(
        statements: [String],
        database: String,
        documentID: UUID,
        rerunSQL: String,
        onSuccess: @escaping @MainActor () -> Void
    ) {
        guard !statements.isEmpty, job == nil, checkWritableOrFail() else { return }
        let combined = statements.joined(separator: "\n")
        guard confirmProdMutationIfNeeded(actionDescription: "UPDATE \(statements.count) row(s) from query result", sql: combined) else {
            return
        }
        work("正在提交查询结果修改") {
            let worker = try await self.ensureQueryWorker(for: database)
            for stmt in statements {
                let clean = stmt.trimmingCharacters(in: CharacterSet(charactersIn: "; \t\n\r"))
                if !clean.isEmpty {
                    _ = try await worker.executeQuery(clean)
                }
            }
            try Task.checkCancellation()
            self.invalidatePages(in: database)
            onSuccess()
            self.notice = WorkbenchLocalization.string("已从查询结果原位更新 \(statements.count) 行。")
        }
    }

    func runMultiStatement(_ sql: String, document id: UUID) {
        guard let document = documents.first(where: { $0.id == id }),
              case let .query(queryDoc) = document.content,
              !hasWriteDraft else { return }

        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isClientReadOnlyLocked && !DatabaseReadOnlyGuard.isReadOnlySQL(trimmed) {
            failure = WorkbenchLocalization.string("只读安全锁已拦截写入或 DDL 语句。仅允许 SELECT / WITH / EXPLAIN / SHOW 只读查询。")
            return
        }

        if effectiveEnvironmentTier == .prod,
           let hazard = ProductionSafetyGuard.classifySQL(trimmed) {
            if !confirmProdMutationIfNeeded(actionDescription: String(trimmed.prefix(160)), sql: trimmed) {
                notice = hazard
                return
            }
        }

        let statements = JDBCSQLStatementSplitter.split(trimmed)
        let effectiveStatements = statements.isEmpty ? [trimmed] : statements

        work("正在执行 SQL", queryOnly: true) {
            let startClock = ContinuousClock.now
            let name = document.database
            let worker = try await self.ensureQueryWorker(for: name)

            var inTx = queryDoc.inTransaction
            if !queryDoc.autoCommit && !inTx && self.profile?.engine != .clickHouse {
                if let started = try? await worker.txControl(.begin) {
                    inTx = started
                }
            }

            var results: [DatabaseQueryStatementResult] = []
            var messages: [DatabaseQueryExecutionMessage] = []
            var overallSucceeded = true

            for (idx, stmt) in effectiveStatements.enumerated() {
                let stmtStart = ContinuousClock.now
                do {
                    let res = try await worker.queryEx(stmt, maxRows: 1000, offset: 0)
                    try Task.checkCancellation()
                    let ms = Self.milliseconds(since: stmtStart)
                    if !res.columns.isEmpty {
                        let canMore = res.truncated && res.rows.count < 10_000 && DatabaseReadOnlyGuard.isReadOnlySQL(stmt)
                        results.append(DatabaseQueryStatementResult(
                            index: idx + 1,
                            sql: stmt,
                            result: res,
                            durationMs: ms,
                            canLoadMore: canMore
                        ))
                        messages.append(DatabaseQueryExecutionMessage(
                            index: idx + 1,
                            sql: stmt,
                            summary: WorkbenchLocalization.string("返回 \(res.rows.count) 行\(res.truncated ? "（可继续加载）" : "")"),
                            durationMs: ms,
                            isError: false
                        ))
                    } else {
                        let summary = res.updates >= 0
                            ? WorkbenchLocalization.string("执行成功，影响 \(res.updates) 行")
                            : WorkbenchLocalization.string("执行成功")
                        messages.append(DatabaseQueryExecutionMessage(
                            index: idx + 1,
                            sql: stmt,
                            summary: summary,
                            durationMs: ms,
                            isError: false
                        ))
                    }
                } catch {
                    overallSucceeded = false
                    let ms = Self.milliseconds(since: stmtStart)
                    let errMsg = (error as? JDBCError)?.workbenchDescription() ?? error.localizedDescription
                    messages.append(DatabaseQueryExecutionMessage(
                        index: idx + 1,
                        sql: stmt,
                        summary: errMsg,
                        durationMs: ms,
                        isError: true
                    ))
                    if await worker.closed {
                        self.queryWorkers.removeValue(forKey: name)
                    }
                    self.update(id) { content in
                        guard case var .query(query) = content else { return }
                        query.executedSQL = trimmed
                        query.result = results.first?.result
                        query.statementResults = results
                        query.executionMessages = messages
                        query.activeSubTab = -1
                        query.inTransaction = inTx
                        content = .query(query)
                    }
                    let totalMs = Self.milliseconds(since: startClock)
                    DatabaseSavedQueriesStore.shared.recordHistory(
                        sql: trimmed,
                        engine: self.profile?.engine,
                        connectionName: self.profile?.name ?? "",
                        database: name,
                        statementCount: effectiveStatements.count,
                        durationMs: totalMs,
                        succeeded: false
                    )
                    throw error
                }
            }

            if !queryDoc.autoCommit && self.profile?.engine != .clickHouse {
                if let status = try? await worker.txControl(.status) {
                    inTx = status
                }
            }

            let totalMs = Self.milliseconds(since: startClock)
            DatabaseSavedQueriesStore.shared.recordHistory(
                sql: trimmed,
                engine: self.profile?.engine,
                connectionName: self.profile?.name ?? "",
                database: name,
                statementCount: effectiveStatements.count,
                durationMs: totalMs,
                succeeded: overallSucceeded
            )

            self.update(id) { content in
                guard case var .query(query) = content else { return }
                query.executedSQL = trimmed
                query.result = results.first?.result
                query.statementResults = results
                query.executionMessages = messages
                query.activeSubTab = results.isEmpty ? -1 : 0
                query.inTransaction = inTx
                content = .query(query)
            }
        }
    }

    func loadMoreQueryRows(documentID: UUID, resultIndex: Int) {
        guard job == nil, !hasWriteDraft,
              let document = documents.first(where: { $0.id == documentID }),
              case let .query(queryDoc) = document.content,
              queryDoc.statementResults.indices.contains(resultIndex) else { return }
        let item = queryDoc.statementResults[resultIndex]
        let currentRows = item.result.rows.count
        guard item.canLoadMore, currentRows < 10_000 else { return }
        let batchSize = UInt32(min(1000, 10_000 - currentRows))

        work("正在继续加载 1000 行", queryOnly: true) {
            let worker = try await self.ensureQueryWorker(for: document.database)
            let nextChunk = try await worker.queryEx(item.sql, maxRows: batchSize, offset: UInt32(currentRows))
            try Task.checkCancellation()
            let combinedRows = item.result.rows + nextChunk.rows
            let stillTruncated = nextChunk.truncated && combinedRows.count < 10_000 && !nextChunk.rows.isEmpty
            let merged = TabularResult(
                columns: item.result.columns,
                rows: combinedRows,
                truncated: nextChunk.truncated,
                updates: item.result.updates
            )
            self.update(documentID) { content in
                guard case var .query(q) = content, q.statementResults.indices.contains(resultIndex) else { return }
                q.statementResults[resultIndex].result = merged
                q.statementResults[resultIndex].canLoadMore = stillTruncated
                if resultIndex == 0 { q.result = merged }
                content = .query(q)
            }
            self.notice = WorkbenchLocalization.string("已累计加载 \(combinedRows.count) 行。")
        }
    }

    func setQueryActiveSubTab(_ subTab: Int, document id: UUID) {
        update(id) { content in
            guard case var .query(query) = content else { return }
            query.activeSubTab = subTab
            content = .query(query)
        }
    }

    func toggleQueryAutoCommit(documentID: UUID) {
        guard job == nil,
              let document = documents.first(where: { $0.id == documentID }),
              case let .query(queryDoc) = document.content else { return }
        if profile?.engine == .clickHouse {
            failure = WorkbenchLocalization.string("ClickHouse 为自动提交引擎，不支持手动事务。")
            return
        }
        if !checkWritableOrFail() { return }
        let targetAuto = !queryDoc.autoCommit
        work(targetAuto ? "正在切回自动提交" : "正在开启手动事务") {
            let worker = try await self.ensureQueryWorker(for: document.database)
            let inTx: Bool
            if targetAuto {
                if queryDoc.inTransaction {
                    _ = try await worker.txControl(.commit)
                }
                inTx = false
            } else {
                inTx = try await worker.txControl(.begin)
            }
            self.update(documentID) { content in
                guard case var .query(q) = content else { return }
                q.autoCommit = targetAuto
                q.inTransaction = inTx
                content = .query(q)
            }
            self.notice = WorkbenchLocalization.string(targetAuto ? "已切回 Auto-Commit 自动提交模式。" : "已开启手动事务模式（BEGIN），执行后请点击 Commit 或 Rollback。")
        }
    }

    func commitQueryTransaction(documentID: UUID) {
        guard job == nil,
              let document = documents.first(where: { $0.id == documentID }),
              case let .query(queryDoc) = document.content else { return }
        work("正在提交事务 (COMMIT)") {
            let worker = try await self.ensureQueryWorker(for: document.database)
            var inTx = try await worker.txControl(.commit)
            if !queryDoc.autoCommit {
                inTx = (try? await worker.txControl(.begin)) ?? false
            }
            self.update(documentID) { content in
                guard case var .query(q) = content else { return }
                q.inTransaction = inTx
                content = .query(q)
            }
            self.invalidatePages(in: document.database)
            self.notice = WorkbenchLocalization.string("事务已提交 (COMMIT)。")
        }
    }

    func rollbackQueryTransaction(documentID: UUID) {
        guard job == nil,
              let document = documents.first(where: { $0.id == documentID }),
              case let .query(queryDoc) = document.content else { return }
        work("正在回滚事务 (ROLLBACK)") {
            let worker = try await self.ensureQueryWorker(for: document.database)
            var inTx = try await worker.txControl(.rollback)
            if !queryDoc.autoCommit {
                inTx = (try? await worker.txControl(.begin)) ?? false
            }
            self.update(documentID) { content in
                guard case var .query(q) = content else { return }
                q.inTransaction = inTx
                content = .query(q)
            }
            self.notice = WorkbenchLocalization.string("事务已回滚 (ROLLBACK)。")
        }
    }

    // MARK: - Saved Queries

    func saveQueryDocument(_ id: UUID, title: String) {
        guard let document = documents.first(where: { $0.id == id }),
              case let .query(queryDoc) = document.content else { return }
        let saved = DatabaseSavedQueriesStore.shared.saveQuery(
            id: queryDoc.savedQueryID,
            title: title,
            sql: queryDoc.sql,
            engine: profile?.engine,
            connectionID: profile?.id,
            database: document.database
        )
        update(id) { content in
            guard case var .query(q) = content else { return }
            q.savedQueryID = saved.id
            q.customTitle = saved.title
            content = .query(q)
        }
        notice = WorkbenchLocalization.string("已保存查询「\(saved.title)」。")
    }

    func openSQLInQueryTab(
        _ sql: String,
        title: String?,
        savedQueryID: UUID? = nil,
        in database: String? = nil,
        createNew: Bool = true
    ) {
        guard connected, job == nil, !hasWriteDraft else { return }
        if !createNew, let active = activeDocument, case .query = active.content {
            update(active.id) { content in
                guard case var .query(q) = content else { return }
                q.sql = sql
                if let title { q.customTitle = title }
                if let savedQueryID { q.savedQueryID = savedQueryID }
                content = .query(q)
            }
            return
        }
        if let savedQueryID, let existing = documents.first(where: {
            if case let .query(q) = $0.content { return q.savedQueryID == savedQueryID }
            return false
        }) {
            activateDocument(existing.id)
            setSQL(sql, document: existing.id)
            return
        }
        guard let db = database ?? activeDatabase ?? databases.first(where: { branches[$0] != nil }),
              branches[db] != nil else { return }
        guard documents.count < documentLimit else {
            failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
            return
        }
        queryNumber += 1
        var q = DatabaseQueryDocument(number: queryNumber)
        q.sql = sql
        q.customTitle = title
        q.savedQueryID = savedQueryID
        let doc = DatabaseDocument(database: db, content: .query(q))
        documents.append(doc)
        activateDocument(doc.id)
    }

    // MARK: - Table Structure Designer, Inline Create Table & Foreign Key Navigation

    func openCreateTableDesigner(in database: String? = nil) {
        guard job == nil, !hasWriteDraft,
              let db = database ?? activeDatabase,
              branches[db] != nil else { return }
        if let existing = documents.first(where: { doc in
            guard doc.database == db, case let .structure(s) = doc.content else { return false }
            return s.isNewTable
        }) {
            activateDocument(existing.id)
            return
        }
        guard documents.count < documentLimit else {
            failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
            return
        }
        let eng = profile?.engine ?? .mysql
        let defaultSchema = DatabaseAdminSQL.defaultSchema(for: eng, fallbackDatabase: db)
        let placeholderIdentity = JDBCObject(
            id: 0,
            catalog: db,
            schema: defaultSchema,
            name: "",
            type: "TABLE",
            comment: ""
        ).identity
        let doc = DatabaseDocument(
            database: db,
            content: .structure(DatabaseStructureDocument(
                object: placeholderIdentity,
                structure: nil,
                ddlText: nil,
                isNewTable: true
            ))
        )
        documents.append(doc)
        activateDocument(doc.id)
    }

    func openTableStructure(_ item: JDBCObject, in name: String, appendNewColumn: Bool = false) {
        guard branches[name]?.items.contains(item) == true, job == nil, !hasWriteDraft else { return }
        let key = item.identity
        if let existing = documents.first(where: { doc in
            guard doc.database == name, case let .structure(s) = doc.content else { return false }
            return !s.isNewTable && s.object == key
        }) {
            if appendNewColumn {
                update(existing.id) { content in
                    guard case var .structure(s) = content else { return }
                    s.pendingAppendColumnNonce = UUID()
                    content = .structure(s)
                }
            }
            activateDocument(existing.id)
            return
        }
        guard documents.count < documentLimit else {
            failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
            return
        }
        let doc = DatabaseDocument(
            database: name,
            content: .structure(DatabaseStructureDocument(
                object: key,
                pendingAppendColumnNonce: appendNewColumn ? UUID() : nil
            ))
        )
        documents.append(doc)
        activateDocument(doc.id)
    }

    func reloadStructureDocument(_ id: UUID) {
        guard job == nil, !hasWriteDraft,
              let document = documents.first(where: { $0.id == id }),
              case let .structure(structureDoc) = document.content else { return }
        work("正在读取表结构") {
            try await self.loadStructure(id: id, database: document.database, objectKey: structureDoc.object)
        }
    }

    func loadStructure(id: UUID, database: String, objectKey: JDBCRelationIdentity) async throws {
        guard let worker = workerForBrowse(in: database),
              let item = liveObject(objectKey, in: database) else {
            throw JDBCError(localizing: "该表不再可用，请刷新左侧对象树。")
        }
        let structure = try await worker.tableStructure(handle: item.id, schema: item.schema, table: item.name)
        let ddl = try? await worker.definition(of: item.id)
        try Task.checkCancellation()
        update(id) { content in
            guard case var .structure(doc) = content else { return }
            doc.structure = structure
            doc.ddlText = ddl?.text
            content = .structure(doc)
        }
    }

    func previewIndexOrFKDDL(_ request: JDBCManageIndexOrFKRequest, database: String) async throws -> String {
        var previewReq = request
        previewReq.apply = false
        let worker = try await openDedicatedWorker(for: database)
        defer { Task { await worker.close() } }
        return try await worker.manageIndexOrFK(previewReq)
    }

    func executeIndexOrFKMutation(_ request: JDBCManageIndexOrFKRequest, documentID: UUID, database: String) {
        guard checkWritableOrFail() else { return }
        guard confirmProdMutationIfNeeded(actionDescription: "\(request.action) on \(request.table)") else { return }
        work("正在变更索引/外键约束") {
            let worker = try await self.openDedicatedWorker(for: database)
            defer { Task { await worker.close() } }
            _ = try await worker.manageIndexOrFK(request)
            try Task.checkCancellation()
            if let doc = self.documents.first(where: { $0.id == documentID }),
               case let .structure(structureDoc) = doc.content {
                try await self.loadStructure(id: documentID, database: database, objectKey: structureDoc.object)
            }
            self.invalidatePages(in: database)
            self.notice = WorkbenchLocalization.string("表索引或外键约束已更新。")
        }
    }

    func jumpToForeignKeyParent(
        database: String,
        refSchema: String,
        refTable: String,
        filterPairs: [(columnName: String, value: String)]
    ) {
        guard connected, job == nil, !hasWriteDraft,
              let items = branches[database]?.items else { return }
        let targetObj = items.first(where: {
            $0.name.caseInsensitiveCompare(refTable) == .orderedSame &&
            (refSchema.isEmpty || $0.schema.isEmpty || $0.schema.caseInsensitiveCompare(refSchema) == .orderedSame)
        }) ?? items.first(where: { $0.name.caseInsensitiveCompare(refTable) == .orderedSame })

        guard let targetObj else {
            failure = WorkbenchLocalization.string("在当前库中未找到外键关联的父表「\(refTable)」。")
            return
        }

        let key = targetObj.identity
        let docID: UUID
        if let existing = documents.first(where: { doc in
            guard doc.database == database, case let .table(t) = doc.content else { return false }
            return t.object == key
        }) {
            docID = existing.id
        } else {
            guard documents.count < documentLimit else {
                failure = WorkbenchLocalization.string("请先关闭一个标签（最多 \(documentLimit) 个）。")
                return
            }
            let created = DatabaseDocument(database: database, content: .table(DatabaseTableDocument(object: key)))
            documents.append(created)
            docID = created.id
        }

        activeDocumentID = docID
        activeDatabase = database
        expandedDatabases.insert(database)
        let validPairs = filterPairs.filter { !$0.columnName.isEmpty }
        guard !validPairs.isEmpty else {
            activateDocument(docID)
            return
        }

        // Race-free deterministic composite FK jump: resolves target columns & executes filtered browse in a single work transaction!
        work("正在跳转外键关联父表") {
            guard let worker = self.workerForBrowse(in: database),
                  let live = self.liveObject(key, in: database),
                  let currentDoc = self.documents.first(where: { $0.id == docID }),
                  case var .table(tableDoc) = currentDoc.content else { return }

            var colNames = tableDoc.page?.result.columns ?? tableDoc.columnMeta.map(\.name)
            if colNames.isEmpty {
                if let st = try? await worker.tableStructure(handle: live.id, schema: live.schema, table: live.name), !st.columns.isEmpty {
                    colNames = st.columns.map(\.name)
                } else if let cols = try? await worker.columns(of: live.id) {
                    colNames = cols.rows.compactMap { $0.first?.value }
                }
            }

            var builtFilters: [JDBCFilter] = []
            for pair in validPairs {
                if let colIdx = colNames.firstIndex(where: { $0.caseInsensitiveCompare(pair.columnName) == .orderedSame }) {
                    var f = JDBCFilter()
                    f.column = colIdx
                    f.operation = .equal
                    f.value = pair.value
                    builtFilters.append(f)
                }
            }
            tableDoc.request.offset = 0
            tableDoc.request.matchAny = false
            tableDoc.request.filters = builtFilters
            tableDoc.previousOffsets = []
            try await self.readPage(docID, database: database, table: tableDoc)
            self.externalFilterRevealToken = UUID()
            let summary = validPairs.map { "\($0.columnName)=\($0.value)" }.joined(separator: ", ")
            self.notice = WorkbenchLocalization.string("已穿透定位到父表 \(refTable) (\(summary))。")
        }
    }

    // MARK: - Op 38..40 & Value Inspector Write-Back

    func writeBackCellFromInspector(documentID: UUID, row: Int, column: Int, value: String?, isNull: Bool) {
        guard checkWritableOrFail(), job == nil,
              let doc = documents.first(where: { $0.id == documentID }),
              case let .table(table) = doc.content,
              let page = table.page,
              page.canEdit(row: row, column: column),
              let worker = workerForBrowse(in: doc.database) else {
            failure = WorkbenchLocalization.string("当前单元格不可直接写回（缺少主键快照或处于只读模式）。")
            return
        }
        let replacement: String? = isNull ? nil : (value ?? "")
        if effectiveEnvironmentTier == .prod {
            guard confirmProdMutationIfNeeded(actionDescription: "UPDATE \(table.object.name).\(page.result.columns[column])") else { return }
        }
        work("正在写回单元格修改") {
            try await worker.performOperation(.edit(snapshot: page.snapshot, row: row, column: column, value: replacement))
            try Task.checkCancellation()
            try await self.readPage(documentID, database: doc.database, table: table)
            self.invalidatePages(in: doc.database, except: documentID)
            self.notice = WorkbenchLocalization.string("已从值查看器更新 1 个单元格。")
        }
    }

    func fetchFullCellLob(inspected: DatabaseInspectedCell, database: String, schema: String, table: String) async throws -> JDBCFetchFullLobResponse {
        let worker = try await openDedicatedWorker(for: database)
        defer { Task { await worker.close() } }
        let req = JDBCFetchFullLobRequest(
            database: database,
            schema: schema,
            table: table,
            column: inspected.columnName,
            pkColumns: inspected.pkColumns,
            pkValues: inspected.pkValues
        )
        return try await worker.fetchFullLob(req)
    }

    func runExplainPlan(_ sql: String, database: String) {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, job == nil else { return }
        let firstStmt = JDBCSQLStatementSplitter.split(trimmed).first ?? trimmed
        work("正在解析 SQL 执行计划 (EXPLAIN)", queryOnly: true) {
            let worker = try await self.openDedicatedWorker(for: database)
            defer { Task { await worker.close() } }
            let plan = try await worker.explainQuery(JDBCExplainQueryRequest(database: database, sql: firstStmt))
            try Task.checkCancellation()
            self.explainPlanModal = (firstStmt, plan)
        }
    }

    func loadExtendedObjects(in database: String, refreshMatView: String = "") {
        guard connected, !loadingExtendedObjectsDBs.contains(database) else { return }
        loadingExtendedObjectsDBs.insert(database)
        let defaultSchema = branches[database]?.items.first(where: { !$0.schema.isEmpty })?.schema ?? ""
        Task {
            defer { loadingExtendedObjectsDBs.remove(database) }
            do {
                let worker = try await openDedicatedWorker(for: database)
                defer { Task { await worker.close() } }
                let resp = try await worker.listExtendedObjects(
                    JDBCListExtendedObjectsRequest(
                        database: database,
                        schema: defaultSchema,
                        kind: "all",
                        refreshMatView: refreshMatView
                    )
                )
                extendedObjectsByDB[database] = resp.objects
                if let refreshed = resp.refreshed, !refreshed.isEmpty {
                    notice = WorkbenchLocalization.string("已刷新物化视图「\(refreshed)」。")
                }
            } catch {
                failure = (error as? JDBCError)?.workbenchDescription() ?? error.localizedDescription
            }
        }
    }

    var activeUncommittedTransactionDocument: DatabaseDocument? {
        if let active = activeDocument, case let .query(q) = active.content, q.inTransaction && !q.autoCommit {
            return active
        }
        return documents.first { doc in
            if case let .query(q) = doc.content { return q.inTransaction && !q.autoCommit }
            return false
        }
    }

    // MARK: - API Cross-Stack Assertion & AI Copilot Context Hooks

    func evaluateReadOnlyAssertionSQL(_ sql: String) async throws -> TabularResult {
        guard connected else {
            throw JDBCError(localizing: "数据库连接未就绪。")
        }
        guard DatabaseReadOnlyGuard.isReadOnlySQL(sql) else {
            throw JDBCError(localizing: "API 落库断言仅允许只读 SELECT / WITH 查询。")
        }
        let db = activeDatabase ?? databases.first
        let worker = try await openDedicatedWorker(for: db)
        defer { Task { await worker.close() } }
        return try await worker.queryEx(sql, maxRows: 5, offset: 0)
    }

    func activeTableDDLForCopilot() async -> String? {
        if let definition, !definition.text.isEmpty {
            return definition.text
        }
        guard let doc = activeDocument else { return nil }
        switch doc.content {
        case let .structure(s):
            return s.ddlText
        case let .table(t):
            guard let worker = workerForBrowse(in: doc.database),
                  let item = liveObject(t.object, in: doc.database) else { return nil }
            return (try? await worker.definition(of: item.id))?.text
        default:
            return nil
        }
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let elapsed = ContinuousClock.now - start
        return max(0, elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
