import Dispatch
import Foundation
import os
import WorkbenchCore

private final class ReleaseHook: Sendable {
    private let callback: OSAllocatedUnfairLock<(@Sendable () -> Void)?>
    init(_ action: (@Sendable () -> Void)?) { self.callback = OSAllocatedUnfairLock(initialState: action) }
    func runOnce() {
        let action = callback.withLock { current -> (@Sendable () -> Void)? in
            defer { current = nil }
            return current
        }
        action?()
    }
    deinit { runOnce() }
}

/// Unified SQL session actor dispatching to built-in native engines (SQLite / ClickHouse)
/// or out-of-process native SQL plugin lanes.
public actor JDBCSession: ObjectTreeSession, QuerySession, ObjectDetailSession, OperationPreviewSession {
    private enum Backend {
        case sqlite(SQLiteNativeBackend)
        case clickHouse(ClickHouseNativeBackend)
        case plugin(JDBCTransport)
    }

    private let queue = DispatchSerialQueue(label: "com.fastshell.workbench.jdbc-session", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let engine: JDBCEngine
    private var backend: Backend
    private let treeSessionID = UUID()
    private var localCatalogItems: [JDBCTreeItem] = []
    private var releaseHook: ReleaseHook?

    init(_ launch: JDBCLaunch) {
        self.engine = launch.engine
        switch (launch.mode, launch.engine) {
        case (.builtIn, .sqlite):
            self.backend = .sqlite(SQLiteNativeBackend())
        case (.builtIn, .clickHouse):
            self.backend = .clickHouse(ClickHouseNativeBackend())
        default:
            self.backend = .plugin(JDBCTransport(launch))
        }
    }

    func open(_ profile: JDBCConnection, password: String) throws {
        let hook = ReleaseHook(profile.onClose)
        guard closed, engine == profile.engine, password.utf8.count <= 4096, !password.utf8.contains(0) else {
            hook.runOnce()
            throw JDBCError(localizing: "连接参数无效。")
        }
        self.releaseHook = hook
        do {
            try Task.checkCancellation()

        switch backend {
        case .sqlite(let sqlite):
            let resolvedPath = URL(fileURLWithPath: profile.database).resolvingSymlinksInPath().path
            try sqlite.open(path: resolvedPath, readWrite: profile.readWrite)

        case .clickHouse(let ch):
            try ch.open(profile, password: password)

        case .plugin(var transport):
            var payload = JDBCWire()
            payload.text(profile.host)
            payload.integer(profile.port)
            payload.text(profile.database)
            payload.text(profile.user)
            payload.text(password)
            payload.integer(UInt8(profile.tls.rawValue))
            let sniOverride = profile.tlsServerName?.trimmingCharacters(in: .whitespaces) ?? ""
            let socks5Override = profile.socks5Proxy?.trimmingCharacters(in: .whitespaces) ?? ""
            let trailingOptionText: String = {
                if !socks5Override.isEmpty {
                    struct ConnectOpts: Encodable {
                        let tlsServerName: String
                        let socks5Proxy: String
                    }
                    if let encoded = try? JSONEncoder().encode(ConnectOpts(tlsServerName: sniOverride, socks5Proxy: socks5Override)),
                       let str = String(data: encoded, encoding: .utf8) {
                        return str
                    }
                }
                return sniOverride
            }()
            if let trustedCA = profile.trustedCA {
                guard profile.engine.acceptsCustomCA, profile.tls == .verify,
                      (1...JDBCConnection.maximumCABytes).contains(trustedCA.count) else {
                    throw JDBCError(localizing: "自定义 CA 仅与证书验证模式一起使用。")
                }
                payload.integer(UInt32(trustedCA.count))
                payload.data.append(trustedCA)
                if !trailingOptionText.isEmpty { payload.text(trailingOptionText) }
            } else if !trailingOptionText.isEmpty {
                payload.integer(UInt32(0))
                payload.text(trailingOptionText)
            }
            try transport.start()
            do {
                _ = try transport.exchange(1, payload, seconds: 16)
                self.backend = .plugin(transport)
            } catch {
                transport.close()
                self.backend = .plugin(transport)
                throw error
            }
        }
        } catch {
            close()
            throw error
        }
    }

    private func definition(of object: UInt32) throws -> JDBCDDL {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.definition(of: object, preserveSnapshots: true)
        case .clickHouse(let ch):
            return try ch.definition(of: object)
        case .plugin(var transport):
            var body = JDBCWire()
            body.integer(object)
            body.integer(UInt8(1))
            var wire = try withTransport(&transport) { try $0.exchange(8, body) }
            let result = try JDBCDDL(approximate: wire.boolean(), truncated: wire.boolean(), text: wire.text())
            try wire.end()
            return result
        }
    }

    private func columns(of object: UInt32) throws -> TabularResult {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.columns(of: object, preserveSnapshots: true)
        case .clickHouse(let ch):
            return try ch.columns(of: object)
        case .plugin(var transport):
            var input = JDBCWire()
            input.integer(object)
            input.integer(UInt8(1))
            let wire = try withTransport(&transport) { try $0.exchange(3, input) }
            return try decode(wire)
        }
    }

    public func completionColumns(of object: UInt32) throws -> [String] {
        try columns(of: object).rows.compactMap { $0.first }.filter { $0.kind == .text && !$0.value.isEmpty }.map(\.value)
    }

    public func mysqlAISchema(of object: UInt32) throws -> JDBCMySQLAISchema {
        guard case .plugin(var transport) = backend, transport.engine == .mysql else { throw JDBCWire.invalid }
        var input = JDBCWire()
        input.integer(object)
        var wire = try withTransport(&transport) { try $0.exchange(18, input, seconds: 8) }
        func name() throws -> String {
            let text = try wire.text(atMost: 128)
            guard !text.isEmpty, !text.utf8.contains(0) else { throw JDBCWire.invalid }
            return text
        }
        func isLowerASCII(_ byte: UInt8) -> Bool { (97...122).contains(byte) }
        func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
            isLowerASCII(byte) || (65...90).contains(byte) || (48...57).contains(byte)
        }
        let columnCount = try wire.count(atMost: 80)
        guard columnCount > 0 else { throw JDBCWire.invalid }
        var columns: [JDBCMySQLAISchema.Column] = []
        var seenColumns: Set<Data> = []
        var positions: Set<Int> = []
        for _ in 0..<columnCount {
            let label = try name(), numeric = try wire.boolean(), position = try wire.count(atMost: 80)
            let type = try wire.text(atMost: 32), comment = try wire.text(atMost: 512)
            guard let first = type.utf8.first, isLowerASCII(first),
                  type.utf8.dropFirst().allSatisfy({ isLowerASCII($0) || (48...57).contains($0) || $0 == 95 }),
                  !comment.unicodeScalars.contains(where: {
                      switch $0.properties.generalCategory {
                      case .control, .format, .lineSeparator, .paragraphSeparator: true
                      default: false
                      }
                  }),
                  seenColumns.insert(Data(label.utf8)).inserted,
                  position == 0 || positions.insert(position).inserted else { throw JDBCWire.invalid }
            let statusCount = try wire.count(atMost: 16)
            var declaredStatusValues: [String] = []
            if statusCount > 0 {
                let suffixStart = label.utf8.lastIndex(of: 95).map { label.utf8.index(after: $0) } ?? label.utf8.startIndex
                let suffix = String(decoding: label.utf8[suffixStart...], as: UTF8.self).lowercased()
                guard type == "enum", !numeric, suffix == "status" || suffix == "state" else { throw JDBCWire.invalid }
                var seenValues: Set<String> = []
                for _ in 0..<statusCount {
                    let value = try wire.text(atMost: 32)
                    guard let first = value.utf8.first, isASCIIAlphanumeric(first),
                          value.utf8.dropFirst().allSatisfy({ isASCIIAlphanumeric($0) || $0 == 95 || $0 == 45 }),
                          seenValues.insert(value).inserted else { throw JDBCWire.invalid }
                    declaredStatusValues.append(value)
                }
            }
            columns.append(.init(name: label, numeric: numeric, primaryPosition: position, type: type, comment: comment,
                                 declaredStatusValues: declaredStatusValues))
        }
        let primaryArity = try wire.count(atMost: 80)
        guard positions.allSatisfy({ $0 <= primaryArity }) else { throw JDBCWire.invalid }
        var keys: [JDBCMySQLAISchema.ForeignKey] = []
        for _ in 0..<(try wire.count(atMost: 32)) {
            let target = try name(), count = try wire.count(atMost: 6)
            guard count > 0 else { throw JDBCWire.invalid }
            var pairs: [JDBCMySQLAISchema.ForeignKey.Pair] = []
            var sources: Set<Data> = [], targets: Set<Data> = []
            for _ in 0..<count {
                let from = try name(), to = try name()
                let fromBytes = Data(from.utf8)
                guard seenColumns.contains(fromBytes), sources.insert(fromBytes).inserted,
                      targets.insert(Data(to.utf8)).inserted else { throw JDBCWire.invalid }
                pairs.append(.init(sourceColumn: from, referencedColumn: to))
            }
            keys.append(.init(referencedTable: target, pairs: pairs))
        }
        try wire.end()
        return .init(columns: columns, primaryArity: primaryArity, foreignKeys: keys)
    }

    public func mysqlAIDiscovery(tables: [UInt32], terms: [String]) throws -> JDBCMySQLAIDiscovery {
        guard case .plugin(var transport) = backend, transport.engine == .mysql,
              tables.count <= 12, terms.count <= 8,
              terms.allSatisfy({ (1...60).contains($0.utf8.count) && !$0.utf8.contains(0) }) else { throw JDBCWire.invalid }
        var input = JDBCWire()
        input.integer(UInt8(tables.count))
        for table in tables { input.integer(table) }
        input.integer(UInt8(terms.count))
        for term in terms { input.text(term) }
        var wire = try withTransport(&transport) { try $0.exchange(19, input, seconds: 6) }
        let limited = try wire.boolean()
        var columns: [JDBCMySQLAIDiscovery.ColumnHint] = []
        for _ in 0..<(try wire.count(atMost: 352)) {
            let table = try wire.text(atMost: 128), column = try wire.text(atMost: 128), type = try wire.text(atMost: 32)
            let key: UInt8 = try wire.integer()
            guard !table.isEmpty, !column.isEmpty, !type.isEmpty, key <= 2 else { throw JDBCWire.invalid }
            columns.append(.init(table: table, column: column, type: type, key: key))
        }
        try wire.end()
        return .init(columns: columns, limited: limited)
    }

    public func mysqlAISample(of object: UInt32, columns: [String], rowLimit: Int?) throws -> JDBCMySQLAISample {
        guard case .plugin(var transport) = backend, transport.engine == .mysql,
              (1...80).contains(columns.count), rowLimit.map({ (1...4096).contains($0) }) != false,
              Set(columns.map { Data($0.utf8) }).count == columns.count,
              columns.allSatisfy({ (1...128).contains($0.utf8.count) && !$0.utf8.contains(0) }) else { throw JDBCWire.invalid }
        var input = JDBCWire()
        input.integer(object)
        input.integer(UInt16(rowLimit ?? 0))
        input.integer(UInt8(columns.count))
        for column in columns { input.text(column) }
        var wire = try withTransport(&transport) { try $0.exchange(21, input, seconds: 5) }
        func counter(_ wire: inout JDBCWire) throws -> Int {
            let value: UInt64 = try wire.integer()
            guard let count = Int(exactly: value) else { throw JDBCWire.invalid }
            return count
        }
        let rows = try counter(&wire), hasMore = try wire.boolean(), count = Int(try wire.integer() as UInt8)
        guard rowLimit.map({ rows <= $0 }) != false, !hasMore || rows == rowLimit,
              count <= columns.count, count != 0 || rows == 0 else { throw JDBCWire.invalid }
        var summaries: [JDBCMySQLAISample.Column] = []
        var indices = Set<Int>()
        for _ in 0..<count {
            let index = Int(try wire.integer() as UInt8), nulls = try counter(&wire)
            let distinct = try counter(&wire), signs: UInt8 = try wire.integer()
            guard columns.indices.contains(index), indices.insert(index).inserted, nulls <= rows, distinct <= rows - nulls,
                  (distinct == 0) == (nulls == rows), signs <= 7, signs.nonzeroBitCount <= distinct else { throw JDBCWire.invalid }
            summaries.append(.init(index: index, nulls: nulls, distinct: distinct, numericSigns: signs))
        }
        try wire.end()
        return .init(rows: rows, hasMore: hasMore, columns: summaries)
    }

    public func executeQuery(_ sql: String) throws -> TabularResult {
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, sql.utf8.count <= 65536, !sql.utf8.contains(0) else {
            throw JDBCError(localizing: "请输入 SQL（最多 64 KiB）。")
        }
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.executeQuery(sql)
        case .clickHouse(let ch):
            return try ch.executeQuery(sql)
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(sql)
            let wire = try withTransport(&transport) { try $0.exchange(5, input) }
            return try decode(wire)
        }
    }

    public func queryEx(_ sql: String, maxRows: UInt32 = 1000, offset: UInt32 = 0) throws -> TabularResult {
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              sql.utf8.count <= JDBCGridLimits.cellBytes, !sql.utf8.contains(0) else {
            throw JDBCError(localizing: "请输入有效的 SQL 语句。")
        }
        let clampedMax = min(max(maxRows, 1), 10_000)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.queryEx(sql, maxRows: Int(clampedMax), offset: Int(offset))
        case .clickHouse(let ch):
            return try ch.queryEx(sql, maxRows: Int(clampedMax), offset: Int(offset))
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(sql)
            input.integer(clampedMax)
            input.integer(offset)
            let wire = try withTransport(&transport) { try $0.exchange(27, input) }
            return try decode(wire, maxRows: Int(clampedMax))
        }
    }

    public func txControl(_ action: JDBCTxAction) throws -> Bool {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.txControl(action)
        case .clickHouse:
            if action == .status { return false }
            throw JDBCError(localizing: "ClickHouse 为无事务自动提交引擎，不支持手动开启/回滚事务。")
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(action.rawValue)
            var wire = try withTransport(&transport) { try $0.exchange(28, input, seconds: 20) }
            let jsonText = try wire.text(atMost: 4096)
            try wire.end()
            struct TxReply: Decodable { let inTransaction: Bool }
            guard let parsed = try? JSONDecoder().decode(TxReply.self, from: Data(jsonText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed.inTransaction
        }
    }

    public func exportData(_ request: JDBCExportRequest) throws -> JDBCExportResponse {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.exportData(request)
        case .clickHouse(let ch):
            return try ch.exportData(request)
        case .plugin(var transport):
            var input = JDBCWire()
            let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
            input.text(json)
            var wire = try withTransport(&transport) { try $0.exchange(29, input, seconds: 1800) }
            let replyText = try wire.text(atMost: 65_536)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCExportResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func runSQLFile(path: String, continueOnError: Bool) throws -> JDBCRunSQLFileResponse {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.runSQLFile(path: path, continueOnError: continueOnError)
        case .clickHouse(let ch):
            return try ch.runSQLFile(path: path, continueOnError: continueOnError)
        case .plugin(var transport):
            var input = JDBCWire()
            let req = JDBCRunSQLFileRequest(filePath: path, continueOnError: continueOnError)
            input.text(String(decoding: try JSONEncoder().encode(req), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(30, input, seconds: 1800) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCRunSQLFileResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func importData(_ request: JDBCImportRequest) throws -> JDBCImportResponse {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.importData(request)
        case .clickHouse(let ch):
            return try ch.importData(request)
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(31, input, seconds: 1800) }
            let replyText = try wire.text(atMost: 65_536)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCImportResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func tableStructure(handle: UInt32? = nil, schema: String = "", table: String = "") throws -> JDBCTableStructure {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.tableStructure(handle: handle, table: table)
        case .clickHouse(let ch):
            return try ch.tableStructure(handle: handle, schema: schema, table: table)
        case .plugin(var transport):
            var input = JDBCWire()
            if let handle {
                input.integer(handle)
            } else {
                struct Target: Encodable { let schema: String; let table: String }
                input.text(String(decoding: try JSONEncoder().encode(Target(schema: schema, table: table)), as: UTF8.self))
            }
            var wire = try withTransport(&transport) { try $0.exchange(32, input, seconds: 25) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCTableStructure.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func processList() throws -> [JDBCProcessItem] {
        switch backend {
        case .sqlite:
            return []
        case .clickHouse(let ch):
            return try ch.processList()
        case .plugin(var transport):
            var wire = try withTransport(&transport) { try $0.exchange(33, JDBCWire(), seconds: 20) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode([JDBCProcessItem].self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func killProcess(id: String, queryOnly: Bool) throws -> JDBCKillProcessResponse {
        switch backend {
        case .sqlite:
            throw JDBCError(localizing: "本地 SQLite 文件连接无远程会话进程。")
        case .clickHouse(let ch):
            return try ch.killProcess(id: id)
        case .plugin(var transport):
            struct Req: Encodable { let id: String; let queryOnly: Bool }
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(Req(id: id, queryOnly: queryOnly)), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(34, input, seconds: 20) }
            let replyText = try wire.text(atMost: 65_536)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCKillProcessResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func aiSchemaUniversal(schema: String? = nil, maxTables: Int = 200) throws -> JDBCUniversalAISchema {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.aiSchemaUniversal(maxTables: maxTables)
        case .clickHouse(let ch):
            return try ch.aiSchemaUniversal(schema: schema, maxTables: maxTables)
        case .plugin(var transport):
            struct Req: Encodable { let schema: String?; let maxTables: Int }
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(Req(schema: schema, maxTables: maxTables)), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(35, input, seconds: 25) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCUniversalAISchema.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func aiSampleUniversal(schema: String, table: String, columns: [String], sampleLimit: Int = 256) throws -> JDBCUniversalAISample {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.aiSampleUniversal(table: table, columns: columns, sampleLimit: sampleLimit)
        case .clickHouse(let ch):
            return try ch.aiSampleUniversal(schema: schema, table: table, columns: columns, sampleLimit: sampleLimit)
        case .plugin(var transport):
            struct Req: Encodable { let schema: String; let table: String; let columns: [String]; let sampleLimit: Int }
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(Req(schema: schema, table: table, columns: columns, sampleLimit: sampleLimit)), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(36, input, seconds: 20) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCUniversalAISample.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func manageIndexOrFK(_ request: JDBCManageIndexOrFKRequest) throws -> String {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.manageIndexOrFK(request)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持通过设计器直接修改索引或外键。")
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(37, input, seconds: 30) }
            let ddl = try wire.text(atMost: 65_536)
            try wire.end()
            return ddl
        }
    }

    public func fetchFullLob(_ request: JDBCFetchFullLobRequest) throws -> JDBCFetchFullLobResponse {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.fetchFullLob(request)
        case .clickHouse(let ch):
            return try ch.fetchFullLob(request)
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(38, input, seconds: 45) }
            let replyText = try wire.text(atMost: 24 * 1024 * 1024)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCFetchFullLobResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func listExtendedObjects(_ request: JDBCListExtendedObjectsRequest) throws -> JDBCListExtendedObjectsResponse {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.listExtendedObjects(request)
        case .clickHouse(let ch):
            return try ch.listExtendedObjects(request)
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(39, input, seconds: 30) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCListExtendedObjectsResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func explainQuery(_ request: JDBCExplainQueryRequest) throws -> JDBCExplainQueryResponse {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.explainQuery(request)
        case .clickHouse(let ch):
            return try ch.explainQuery(request)
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(40, input, seconds: 35) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCExplainQueryResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func dumpDatabase(_ request: JDBCDumpDatabaseRequest) throws -> JDBCDumpDatabaseResponse {
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.dumpDatabase(request)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 请使用表格导出功能导出 CSV / JSON / SQL。")
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(41, input, seconds: 3600) }
            let replyText = try wire.text(atMost: 65_536)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCDumpDatabaseResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func diffSchemas(_ request: JDBCDiffSchemasRequest) throws -> JDBCDiffSchemasResponse {
        switch backend {
        case .sqlite:
            throw JDBCError(localizing: "跨环境 Schema 结构对比与同步支持关系型服务器引擎（MySQL / MariaDB / PostgreSQL / SQL Server / Oracle / 达梦 / 人大金仓）。")
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持自动 Schema Diff 迁移脚本生成。")
        case .plugin(var transport):
            var input = JDBCWire()
            input.text(String(decoding: try JSONEncoder().encode(request), as: UTF8.self))
            var wire = try withTransport(&transport) { try $0.exchange(42, input, seconds: 90) }
            let replyText = try wire.text(atMost: JDBCGridLimits.replyBytes)
            try wire.end()
            guard let parsed = try? JSONDecoder().decode(JDBCDiffSchemasResponse.self, from: Data(replyText.utf8)) else {
                throw JDBCWire.invalid
            }
            return parsed
        }
    }

    public func browse(_ object: UInt32, _ options: JDBCTableRequest) throws -> JDBCTablePage {
        guard (0...1_000_000).contains(options.offset), (1...200).contains(options.size),
              options.filters.count <= 16, options.sorts.count <= 8,
              options.filters.allSatisfy({ (0..<128).contains($0.column) && validTableValue($0.value) && validTableValue($0.upperValue) }),
              options.sorts.allSatisfy({ (0..<128).contains($0.column) }) else { throw JDBCError(localizing: "筛选、排序或分页参数无效。") }

        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.browse(object, options)
        case .clickHouse(let ch):
            return try ch.browse(object, options)
        case .plugin(var transport):
            var request = JDBCWire()
            request.integer(object)
            request.integer(UInt32(options.offset))
            request.integer(UInt32(options.size))
            request.integer(options.matchAny ? UInt8(1) : UInt8(0))
            request.integer(UInt32(options.filters.count))
            for item in options.filters {
                request.integer(UInt32(item.column))
                request.integer(item.operation.rawValue)
                request.text(item.value)
                request.text(item.upperValue)
            }
            request.integer(UInt32(options.sorts.count))
            for item in options.sorts {
                request.integer(UInt32(item.column))
                request.integer(item.ascending ? UInt8(1) : UInt8(0))
            }
            request.integer(UInt8(1))
            request.integer(UInt8(1))
            request.integer(UInt8(1))
            var reply = try withTransport(&transport) { try $0.exchange(9, request) }
            let snapshot: UInt32 = try reply.integer()
            let count = try reply.count(atMost: 128)
            var editable: [Bool] = []
            for _ in 0..<count { editable.append(try reply.boolean()) }
            let sql = try reply.text()
            let maskRows = try reply.count(atMost: options.size)
            guard snapshot == 0 ? count == 0 && maskRows == 0 : count > 0 && maskRows > 0 else { throw JDBCWire.invalid }
            var editableCells: [Bool] = []
            editableCells.reserveCapacity(maskRows * count)
            for _ in 0..<(maskRows * count) { editableCells.append(try reply.boolean()) }
            let insertCapable = try reply.boolean()
            let insertCount = try reply.count(atMost: 128)
            guard insertCapable == (insertCount > 0) else { throw JDBCWire.invalid }
            var insertColumns: [JDBCInsertColumn] = []
            for _ in 0..<insertCount {
                let raw: UInt8 = try reply.integer()
                guard (1...7).contains(raw) else { throw JDBCWire.invalid }
                insertColumns.append(.init(rawValue: raw))
            }
            let deleteCount = try reply.count(atMost: options.size)
            var deletableRows: [Bool] = []
            for _ in 0..<deleteCount { deletableRows.append(try reply.boolean()) }
            let result = try decode(reply)
            guard snapshot == 0 || (count == result.columns.count && maskRows == result.rows.count),
                  insertCount == 0 || insertCount == result.columns.count,
                  deleteCount == 0 || (snapshot != 0 && deleteCount == result.rows.count) else { throw JDBCWire.invalid }
            return JDBCTablePage(snapshot: snapshot, editable: editable, editableCells: editableCells,
                                 insertColumns: insertColumns, deletableRows: deletableRows, sql: sql, result: result)
        }
    }

    private func planInsert(object: UInt32, values: [JDBCInsertValue]) throws -> String {
        _ = try insertPayload(object: object, values: values)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewInsert(object: object, values: values)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行，请通过 SQL 编辑器执行 INSERT。")
        case .plugin:
            return try mutationPlan(12, payload: insertPayload(object: object, values: values))
        }
    }

    private func applyInsert(object: UInt32, values: [JDBCInsertValue]) throws {
        _ = try insertPayload(object: object, values: values)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyInsert(object: object, values: values)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行。")
        case .plugin:
            try applyMutation(13, payload: insertPayload(object: object, values: values), expected: 1)
        }
    }

    private func planDelete(snapshot: UInt32, rows: [Int]) throws -> String {
        _ = try deletePayload(snapshot: snapshot, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewDelete(snapshot: snapshot, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接删除行。")
        case .plugin:
            return try mutationPlan(14, payload: deletePayload(snapshot: snapshot, rows: rows), seconds: 25 + 0.3 * Double(rows.count))
        }
    }

    private func applyDelete(snapshot: UInt32, rows: [Int]) throws {
        _ = try deletePayload(snapshot: snapshot, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyDelete(snapshot: snapshot, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接删除行。")
        case .plugin:
            try applyMutation(15, payload: deletePayload(snapshot: snapshot, rows: rows), expected: rows.count,
                              seconds: 25 + 0.7 * Double(rows.count))
        }
    }

    private func planEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws -> String {
        _ = try tableEdit(snapshot: snapshot, row: row, column: column, value: value)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewEdit(snapshot: snapshot, row: row, column: column, value: value)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin(var transport):
            var result = try withTransport(&transport) {
                try $0.exchange(10, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
            }
            let sql = try result.text()
            try result.end()
            return sql
        }
    }

    private func applyEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws {
        _ = try tableEdit(snapshot: snapshot, row: row, column: column, value: value)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyEdit(snapshot: snapshot, row: row, column: column, value: value)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin(var transport):
            var result = try withTransport(&transport) {
                try $0.exchange(11, tableEdit(snapshot: snapshot, row: row, column: column, value: value))
            }
            let updated: Int64 = try result.integer()
            try result.end()
            guard updated == 1 else { throw JDBCError(localizing: "未能确认恰好一行已更新。请刷新数据后核对。") }
        }
    }

    private func planBatchEdit(snapshot: UInt32, edits: [JDBCCellEdit]) throws -> String {
        let payload = try batchEditPayload(snapshot: snapshot, edits: edits)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewBatchEdit(snapshot: snapshot, edits: edits)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin:
            return try mutationPlan(23, payload: payload, seconds: 30 + 0.05 * Double(edits.count))
        }
    }

    private func applyBatchEdit(snapshot: UInt32, edits: [JDBCCellEdit]) throws {
        let payload = try batchEditPayload(snapshot: snapshot, edits: edits)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyBatchEdit(snapshot: snapshot, edits: edits)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持单元格直接修改。")
        case .plugin:
            try applyMutation(24, payload: payload, expected: edits.count, seconds: 45 + 0.05 * Double(edits.count))
        }
    }

    private func planBatchInsert(object: UInt32, rows: [[JDBCInsertValue]]) throws -> String {
        let payload = try batchInsertPayload(object: object, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            return try sqlite.previewBatchInsert(object: object, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行，请通过 SQL 编辑器执行 INSERT。")
        case .plugin:
            return try mutationPlan(25, payload: payload, seconds: 30 + 0.05 * Double(rows.count))
        }
    }

    private func applyBatchInsert(object: UInt32, rows: [[JDBCInsertValue]]) throws {
        let payload = try batchInsertPayload(object: object, rows: rows)
        switch backend {
        case .sqlite(let sqlite):
            try sqlite.applyBatchInsert(object: object, rows: rows)
        case .clickHouse:
            throw JDBCError(localizing: "ClickHouse 暂不支持表格内直接插入行。")
        case .plugin:
            try applyMutation(26, payload: payload, expected: rows.count, seconds: 45 + 0.08 * Double(rows.count))
        }
    }

    private func mutationPlan(_ op: UInt8, payload: JDBCWire, seconds: Double = 25) throws -> String {
        guard case .plugin(var transport) = backend else { throw JDBCWire.invalid }
        var reply = try withTransport(&transport) { try $0.exchange(op, payload, seconds: seconds) }
        let sql = try reply.text()
        try reply.end()
        return sql
    }

    private func applyMutation(_ op: UInt8, payload: JDBCWire, expected: Int, seconds: Double = 25) throws {
        guard case .plugin(var transport) = backend else { throw JDBCWire.invalid }
        var reply = try withTransport(&transport) { try $0.exchange(op, payload, seconds: seconds) }
        let count: Int64 = try reply.integer()
        try reply.end()
        guard count == Int64(expected) else { throw JDBCError(localizing: "无法确认写入结果。请刷新数据后核对，不要重复提交。") }
    }

    private func withTransport<T>(_ transport: inout JDBCTransport, _ work: (inout JDBCTransport) throws -> T) throws -> T {
        defer { self.backend = .plugin(transport) }
        return try work(&transport)
    }

    private func insertPayload(object: UInt32, values: [JDBCInsertValue]) throws -> JDBCWire {
        guard values.count <= 128, Set(values.map(\.column)).count == values.count,
              values.allSatisfy({ (0..<128).contains($0.column) && validInsertCellValue($0.value ?? "") }),
              values.reduce(0, { $0 + ($1.value?.utf8.count ?? 0) }) <= JDBCGridLimits.cellBytes else {
            throw JDBCError(localizing: "新增数据超出大小上限。")
        }
        var input = JDBCWire()
        input.integer(object)
        input.integer(UInt32(values.count))
        for item in values {
            input.integer(UInt32(item.column))
            input.integer(item.value == nil ? UInt8(1) : UInt8(0))
            if let value = item.value { input.text(value) }
        }
        return input
    }

    private func deletePayload(snapshot: UInt32, rows: [Int]) throws -> JDBCWire {
        guard snapshot > 0, (1...200).contains(rows.count), Set(rows).count == rows.count,
              rows.allSatisfy({ (0..<200).contains($0) }) else { throw JDBCError(localizing: "请选择当前页内要删除的行。") }
        var input = JDBCWire()
        input.integer(snapshot)
        input.integer(UInt32(rows.count))
        for row in rows { input.integer(UInt32(row)) }
        return input
    }

    private func validTableValue(_ value: String) -> Bool {
        value.utf8.count <= 4096 && !value.utf8.contains(0)
    }

    private func validInsertCellValue(_ value: String) -> Bool {
        value.utf8.count <= JDBCGridLimits.cellBytes
    }

    private func validBatchCellValue(_ value: String) -> Bool {
        value.utf8.count <= 4 * 1024 * 1024 && !value.utf8.contains(0)
    }

    private func batchEditPayload(snapshot: UInt32, edits: [JDBCCellEdit]) throws -> JDBCWire {
        guard snapshot > 0, (1...1000).contains(edits.count) else {
            throw JDBCError(localizing: "单元格更新参数无效。")
        }
        var totalBytes = 8
        var input = JDBCWire()
        input.integer(snapshot)
        input.integer(UInt32(edits.count))
        for item in edits {
            guard (0..<200).contains(item.row), (0..<128).contains(item.column),
                  validBatchCellValue(item.value ?? "") else {
                throw JDBCError(localizing: "单元格更新参数无效。")
            }
            let text = item.value ?? ""
            totalBytes += 13 + text.utf8.count
            guard totalBytes <= JDBCGridLimits.cellBytes else {
                throw JDBCError(localizing: "新值超过 4 MiB，未更新。")
            }
            input.integer(UInt32(item.row))
            input.integer(UInt32(item.column))
            input.integer(item.value == nil ? UInt8(1) : UInt8(0))
            input.text(text)
        }
        return input
    }

    private func batchInsertPayload(object: UInt32, rows: [[JDBCInsertValue]]) throws -> JDBCWire {
        guard (1...500).contains(rows.count) else {
            throw JDBCError(localizing: "单次最多粘贴新增 500 行。")
        }
        var totalBytes = 8
        var input = JDBCWire()
        input.integer(object)
        input.integer(UInt32(rows.count))
        for values in rows {
            guard values.count <= 128, Set(values.map(\.column)).count == values.count,
                  values.allSatisfy({ (0..<128).contains($0.column) && validBatchCellValue($0.value ?? "") }) else {
                throw JDBCError(localizing: "新增数据超出大小上限。每个字段最多 64 KiB。")
            }
            input.integer(UInt32(values.count))
            totalBytes += 4
            for item in values {
                totalBytes += 5 + (item.value?.utf8.count ?? 0)
                guard totalBytes <= JDBCGridLimits.cellBytes else {
                    throw JDBCError(localizing: "新增数据超出大小上限。单批最多 4 MiB。")
                }
                input.integer(UInt32(item.column))
                input.integer(item.value == nil ? UInt8(1) : UInt8(0))
                if let value = item.value { input.text(value) }
            }
        }
        return input
    }

    private func tableEdit(snapshot: UInt32, row: Int, column: Int, value: String?) throws -> JDBCWire {
        guard snapshot > 0, (0..<200).contains(row), (0..<128).contains(column) else {
            throw JDBCError(localizing: "单元格更新参数无效。")
        }
        guard (value?.utf8.count ?? 0) <= JDBCGridLimits.cellBytes else {
            throw JDBCError(localizing: "新值超过 4 MiB，未更新。")
        }
        var request = JDBCWire()
        request.integer(snapshot)
        request.integer(UInt32(row))
        request.integer(UInt32(column))
        request.integer(value == nil ? UInt8(1) : UInt8(0))
        request.text(value ?? "")
        return request
    }

    public var closed: Bool {
        switch backend {
        case .sqlite(let sqlite): sqlite.isClosed
        case .clickHouse(let ch): ch.isClosed
        case .plugin(let transport): transport.closed
        }
    }

    public func close() {
        switch backend {
        case .sqlite(let sqlite): sqlite.close()
        case .clickHouse(let ch): ch.close()
        case .plugin(var transport):
            transport.close()
            self.backend = .plugin(transport)
        }
        releaseHook?.runOnce()
        releaseHook = nil
    }

    private func decode(_ wire: JDBCWire, maxRows: Int = 500) throws -> TabularResult {
        var body = wire
        let truncated = try body.boolean()
        let updated: Int64 = try body.integer()
        var columns: [String] = []
        for _ in 0..<(try body.count(atMost: 128)) { columns.append(try body.text()) }
        var rows: [[TabularCell]] = []
        for _ in 0..<(try body.count(atMost: max(maxRows, 500))) {
            var row: [TabularCell] = []
            for _ in columns {
                guard let kind = TabularCell.Kind(rawValue: try body.integer()) else { throw JDBCWire.invalid }
                let value = try body.text(atMost: JDBCGridLimits.cellBytes)
                guard kind != .null || value.isEmpty else { throw JDBCWire.invalid }
                row.append(.init(kind: kind, value: value))
            }
            rows.append(row)
        }
        try body.end()
        return .init(columns: columns, rows: rows, truncated: truncated, updates: updated)
    }
}

public enum JDBCTreeRequest: Equatable, Sendable { case catalogs, relations }

public struct JDBCTreeCursor: Sendable {
    fileprivate let session: UUID
    fileprivate let request: JDBCTreeRequest
    fileprivate let token: UInt64
}

public enum JDBCTreeItem: Sendable {
    case catalog(String)
    case relation(JDBCObject)
}

public enum JDBCDetailRequest: Sendable {
    case columns(UInt32), definition(UInt32)
}

public enum JDBCDetail: Sendable {
    case columns(TabularResult), definition(JDBCDDL)
}

public enum JDBCOperation: ConnectorOperation {
    case edit(snapshot: UInt32, row: Int, column: Int, value: String?)
    case batchEdit(snapshot: UInt32, edits: [JDBCCellEdit])
    case insert(object: UInt32, values: [JDBCInsertValue])
    case batchInsert(object: UInt32, rows: [[JDBCInsertValue]])
    case delete(snapshot: UInt32, rows: [Int])

    public var effect: ConnectorOperationEffect {
        switch self {
        case .edit, .batchEdit, .insert, .batchInsert: .modifies
        case .delete: .destructive
        }
    }
}

extension JDBCSession {
    public func listObjects(_ request: JDBCTreeRequest, after cursor: JDBCTreeCursor?) throws -> ConnectorPage<JDBCTreeItem, JDBCTreeCursor> {
        if let cursor, cursor.session != treeSessionID || cursor.request != request { throw JDBCWire.invalid }

        switch backend {
        case .sqlite(let sqlite):
            if cursor == nil {
                switch request {
                case .catalogs:
                    localCatalogItems = []
                case .relations:
                    localCatalogItems = try sqlite.listRelations().map(JDBCTreeItem.relation)
                }
            }
            return pageLocalItems(request: request, after: cursor)

        case .clickHouse(let ch):
            if cursor == nil {
                switch request {
                case .catalogs:
                    localCatalogItems = try ch.listDatabases().map(JDBCTreeItem.catalog)
                case .relations:
                    localCatalogItems = try ch.listRelations().map(JDBCTreeItem.relation)
                }
            }
            return pageLocalItems(request: request, after: cursor)

        case .plugin(var transport):
            var input = JDBCWire()
            input.integer(cursor?.token ?? 0)
            var wire = try withTransport(&transport) { try $0.exchange(request == .relations ? 16 : 17, input) }
            let limited = try wire.boolean()
            let token: UInt64 = try wire.integer()
            let count = try wire.count(atMost: 1000)
            guard token == 0 || (!limited && count > 0 && token != cursor?.token) else { throw JDBCWire.invalid }
            var items: [JDBCTreeItem] = []
            items.reserveCapacity(count)
            for _ in 0..<count {
                switch request {
                case .catalogs:
                    let name = try wire.text()
                    guard !name.isEmpty, !name.utf8.contains(0) else { throw JDBCWire.invalid }
                    items.append(.catalog(name))
                case .relations:
                    items.append(.relation(try JDBCObject(id: wire.integer(), catalog: wire.text(), schema: wire.text(),
                                                          name: wire.text(), type: wire.text(), comment: wire.text())))
                }
            }
            try wire.end()
            let next = token == 0 ? nil : JDBCTreeCursor(session: treeSessionID, request: request, token: token)
            return .init(items: items, next: next, limited: limited)
        }
    }

    private func pageLocalItems(request: JDBCTreeRequest, after cursor: JDBCTreeCursor?) -> ConnectorPage<JDBCTreeItem, JDBCTreeCursor> {
        let start = Int(cursor?.token ?? 0)
        guard start <= localCatalogItems.count else { return .init(items: [], next: nil, limited: false) }
        let pageSize = 1000
        let end = min(start + pageSize, localCatalogItems.count)
        let slice = Array(localCatalogItems[start..<end])
        let next = end < localCatalogItems.count ? JDBCTreeCursor(session: treeSessionID, request: request, token: UInt64(end)) : nil
        return .init(items: slice, next: next, limited: false)
    }

    public func readDetail(_ request: JDBCDetailRequest) throws -> JDBCDetail {
        switch request {
        case .columns(let object): .columns(try columns(of: object))
        case .definition(let object): .definition(try definition(of: object))
        }
    }

    public func previewOperation(_ operation: JDBCOperation) throws -> String {
        switch operation {
        case let .edit(snapshot, row, column, value): try planEdit(snapshot: snapshot, row: row, column: column, value: value)
        case let .batchEdit(snapshot, edits): try planBatchEdit(snapshot: snapshot, edits: edits)
        case let .insert(object, values): try planInsert(object: object, values: values)
        case let .batchInsert(object, rows): try planBatchInsert(object: object, rows: rows)
        case let .delete(snapshot, rows): try planDelete(snapshot: snapshot, rows: rows)
        }
    }

    public func performOperation(_ operation: JDBCOperation) throws {
        switch operation {
        case let .edit(snapshot, row, column, value): try applyEdit(snapshot: snapshot, row: row, column: column, value: value)
        case let .batchEdit(snapshot, edits): try applyBatchEdit(snapshot: snapshot, edits: edits)
        case let .insert(object, values): try applyInsert(object: object, values: values)
        case let .batchInsert(object, rows): try applyBatchInsert(object: object, rows: rows)
        case let .delete(snapshot, rows): try applyDelete(snapshot: snapshot, rows: rows)
        }
    }
}
