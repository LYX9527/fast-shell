import Combine
import FastShellCore
import Foundation
import WorkbenchCore

struct FileSQLColumnMeta: Codable, Equatable, Hashable, Sendable {
    let name: String
    let dataType: String
}

struct MountedFileSQLTable: Identifiable, Equatable, Sendable {
    var id: String { "\(ordinal):\(tableName)" }
    let ordinal: Int
    let tableName: String
    let fileAlias: String
    let shortAlias: String
    let aliases: [String]
    let sourceKind: String
    let filePath: String
    let displaySource: String
    let formatLabel: String
    let columnsMeta: [FileSQLColumnMeta]
    let rowCount: Int
    let sheets: [String]
    let activeSheet: String?

    var columns: [String] { columnsMeta.map(\.name) }

    var sourceURL: URL? {
        guard sourceKind == "local" || sourceKind == "sftp" else { return nil }
        return URL(fileURLWithPath: filePath)
    }

    var sourceBadgeLabel: String {
        switch sourceKind.lowercased() {
        case "s3": return "S3/OSS"
        case "sftp": return "SFTP"
        case "api": return "API"
        case "db": return "DB"
        default: return "LOCAL"
        }
    }
}

private struct WireTableMeta: Decodable, Sendable {
    let ordinal: Int
    let alias: String
    let fileAlias: String
    let shortAlias: String
    let aliases: [String]
    let sourceKind: String
    let filePath: String
    let displaySource: String
    let format: String
    let columns: [FileSQLColumnMeta]
    let rowCountHint: Int?
    let sheets: [String]?
    let activeSheet: String?

    func toModel() -> MountedFileSQLTable {
        MountedFileSQLTable(
            ordinal: ordinal,
            tableName: alias,
            fileAlias: fileAlias,
            shortAlias: shortAlias,
            aliases: aliases,
            sourceKind: sourceKind,
            filePath: filePath,
            displaySource: displaySource,
            formatLabel: format,
            columnsMeta: columns,
            rowCount: rowCountHint ?? 0,
            sheets: sheets ?? [],
            activeSheet: activeSheet
        )
    }
}

private enum WireJsonCell: Decodable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else {
            self = .string("")
        }
    }
}

private struct WireQueryPayload: Decodable, Sendable {
    let columns: [String]
    let columnTypes: [FileSQLColumnMeta]
    let rows: [[WireJsonCell]]
    let tables: [WireTableMeta]
    let elapsedMs: UInt64
    let truncated: Bool
    let resultTruncated: Bool?
}

private struct WireEnvelope<T: Decodable & Sendable>: Decodable, Sendable {
    let ok: Bool
    let data: T?
    let error: String?
    let code: String?
}

/// Machine-readable error codes surfaced by the Rust FileSQL bridge when the on-demand
/// `duckdb.fsplugin` daemon cannot be used.
enum FileSQLPluginErrorCode: String, Sendable {
    case notInstalled = "DUCKDB_PLUGIN_NOT_INSTALLED"
    case invalid = "DUCKDB_PLUGIN_INVALID"
    case crashed = "DUCKDB_PLUGIN_CRASHED"

    /// Codes that mean the plugin must be (re)installed before any call can succeed.
    var requiresInstall: Bool { self == .notInstalled || self == .invalid }
}

struct FederatedQueryOutcome: Sendable {
    let tabular: TabularResult
    let columnTypes: [FileSQLColumnMeta]
    let tables: [MountedFileSQLTable]
    let elapsedMs: UInt64
}

/// Persistent session-scoped embedded DuckDB federated analytical engine bridged via `FastShellCore` C-FFI.
/// Supports full Parquet (ZSTD/LZ4_RAW/SNAPPY/GZIP/DataPageV2/DELTA_BINARY_PACKED/Struct/List/Decimal/Timestamp),
/// CSV/TSV, JSON/NDJSON, Excel (.xlsx/.xls via calamine), and cross-source S3 + API + Database `JOIN`s with zero load-time truncation.
final class DatabaseFileSQLEngine: @unchecked Sendable {
    struct EngineError: LocalizedError, Sendable {
        let message: String
        var code: String? = nil
        var errorDescription: String? { message }
        var pluginCode: FileSQLPluginErrorCode? { code.flatMap(FileSQLPluginErrorCode.init(rawValue:)) }
    }

    private let lock = NSLock()
    private var handle: OpaquePointer?

    init() throws {
        var raw: OpaquePointer?
        let rc = fs_filesql_session_open(&raw)
        guard rc == FS_OK, let raw else {
            throw EngineError(message: WorkbenchLocalization.string("无法初始化内嵌 DuckDB 联邦 SQL 分析引擎 (code \(rc))。"))
        }
        self.handle = raw
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        let current = handle
        handle = nil
        lock.unlock()
        if let current {
            fs_filesql_session_close(current)
        }
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handle != nil
    }

    private func callRPC<T: Decodable & Sendable>(_ requestObject: [String: Any]) throws -> T {
        let requestData = try JSONSerialization.data(withJSONObject: requestObject)
        lock.lock()
        defer { lock.unlock() }
        guard let handle else {
            throw EngineError(message: WorkbenchLocalization.string("内嵌 DuckDB 会话已关闭。"))
        }

        var outPtr: UnsafeMutablePointer<CChar>?
        var outLen: Int = 0
        let rc = requestData.withUnsafeBytes { (rawBuf: UnsafeRawBufferPointer) -> Int32 in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return FS_INVALID }
            return fs_filesql_session_call(handle, base, requestData.count, &outPtr, &outLen)
        }
        defer {
            if let outPtr {
                fs_filesql_string_free(outPtr)
            }
        }
        guard rc == FS_OK, let outPtr else {
            throw EngineError(message: WorkbenchLocalization.string("DuckDB FFI 调用失败 (status \(rc))。"))
        }
        let responseData = Data(bytes: outPtr, count: outLen)
        let envelope = try JSONDecoder().decode(WireEnvelope<T>.self, from: responseData)
        if !envelope.ok {
            throw EngineError(message: envelope.error ?? WorkbenchLocalization.string("DuckDB 执行错误。"), code: envelope.code)
        }
        guard let payload = envelope.data else {
            throw EngineError(message: WorkbenchLocalization.string("DuckDB 未返回有效数据载荷。"))
        }
        return payload
    }

    func mountFile(
        at url: URL,
        preferredTableName: String? = nil,
        sourceKind: String = "local",
        displaySource: String? = nil,
        sheetName: String? = nil,
        ownedTempFile: Bool = false
    ) throws -> MountedFileSQLTable {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var payload: [String: Any] = [
            "op": "mountFile",
            "path": url.path,
            "sourceKind": sourceKind,
            "ownedTempFile": ownedTempFile
        ]
        if let preferredTableName, !preferredTableName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["preferredAlias"] = preferredTableName
        }
        if let displaySource, !displaySource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["displaySource"] = displaySource
        }
        if let sheetName, !sheetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["sheetName"] = sheetName
        }
        let meta: WireTableMeta = try callRPC(payload)
        return meta.toModel()
    }

    func mountAPIJSON(
        name: String,
        jsonBody: String,
        displaySource: String? = nil
    ) throws -> MountedFileSQLTable {
        var payload: [String: Any] = [
            "op": "mountApiJson",
            "name": name,
            "jsonBody": jsonBody
        ]
        if let displaySource, !displaySource.isEmpty {
            payload["displaySource"] = displaySource
        }
        let meta: WireTableMeta = try callRPC(payload)
        return meta.toModel()
    }

    func mountDBResult(
        name: String,
        columns: [(name: String, dataType: String?)],
        rows: [[Any]],
        displaySource: String? = nil
    ) throws -> MountedFileSQLTable {
        let wireCols: [[String: Any]] = columns.map { col in
            var dict: [String: Any] = ["name": col.name]
            if let dt = col.dataType, !dt.isEmpty {
                dict["dataType"] = dt
            }
            return dict
        }
        var payload: [String: Any] = [
            "op": "mountDbResult",
            "name": name,
            "columns": wireCols,
            "rows": rows
        ]
        if let displaySource, !displaySource.isEmpty {
            payload["displaySource"] = displaySource
        }
        let meta: WireTableMeta = try callRPC(payload)
        return meta.toModel()
    }

    func unmount(alias: String) throws -> [MountedFileSQLTable] {
        let list: [WireTableMeta] = try callRPC([
            "op": "unmount",
            "alias": alias
        ])
        return list.map { $0.toModel() }
    }

    func clear() throws {
        let _: [WireTableMeta] = try callRPC(["op": "clear"])
    }

    func listTables() throws -> [MountedFileSQLTable] {
        let list: [WireTableMeta] = try callRPC(["op": "listTables"])
        return list.map { $0.toModel() }
    }

    func listExcelSheets(at url: URL) throws -> [String] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try callRPC([
            "op": "listExcelSheets",
            "path": url.path
        ])
    }

    func queryOutcome(_ sql: String, maxRows: Int = 5_000) throws -> FederatedQueryOutcome {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EngineError(message: WorkbenchLocalization.string("请输入 SQL 查询语句。"))
        }
        let wire: WireQueryPayload = try callRPC([
            "op": "query",
            "sql": trimmed,
            "maxRows": max(1, min(maxRows, 50_000))
        ])

        let isNumericCol: [Bool] = wire.columnTypes.map { meta in
            let upper = meta.dataType.uppercased()
            return upper.contains("INT")
                || upper == "DOUBLE"
                || upper == "FLOAT"
                || upper.hasPrefix("DECIMAL")
                || upper == "NUMERIC"
        }
        let isBlobCol: [Bool] = wire.columnTypes.map { $0.dataType.uppercased() == "BLOB" }

        let tabularRows: [[TabularCell]] = wire.rows.map { row in
            row.enumerated().map { idx, cell in
                let numHint = idx < isNumericCol.count && isNumericCol[idx]
                let blobHint = idx < isBlobCol.count && isBlobCol[idx]
                switch cell {
                case .null:
                    return TabularCell(kind: .null, value: "")
                case let .bool(b):
                    return TabularCell(kind: .text, value: b ? "true" : "false")
                case let .int(i):
                    return TabularCell(kind: .number, value: String(i))
                case let .double(d):
                    if d.rounded(.towardZero) == d, abs(d) < 9_007_199_254_740_991 {
                        return TabularCell(kind: .number, value: String(format: "%.1f", d).hasSuffix(".0") ? String(d) : String(d))
                    }
                    return TabularCell(kind: .number, value: String(d))
                case let .string(s):
                    if blobHint {
                        return TabularCell(kind: .blob, value: s)
                    } else if numHint {
                        return TabularCell(kind: .number, value: s)
                    } else {
                        return TabularCell(kind: .text, value: s)
                    }
                }
            }
        }

        let isTrunc = wire.resultTruncated ?? wire.truncated
        return FederatedQueryOutcome(
            tabular: TabularResult(
                columns: wire.columns,
                rows: tabularRows,
                truncated: isTrunc,
                updates: -1
            ),
            columnTypes: wire.columnTypes,
            tables: wire.tables.map { $0.toModel() },
            elapsedMs: wire.elapsedMs
        )
    }

    func query(_ sql: String, maxRows: Int = 5_000) throws -> TabularResult {
        try queryOutcome(sql, maxRows: maxRows).tabular
    }

    func queryRawJSONData(_ sql: String, maxRows: Int = 5_000) throws -> Data {
        let requestData = try JSONSerialization.data(withJSONObject: [
            "op": "query",
            "sql": sql,
            "maxRows": max(1, min(50_000, maxRows))
        ])
        lock.lock()
        defer { lock.unlock() }
        guard let handle else {
            throw EngineError(message: WorkbenchLocalization.string("内嵌 DuckDB 会话已关闭。"))
        }
        var outPtr: UnsafeMutablePointer<CChar>?
        var outLen: Int = 0
        let rc = requestData.withUnsafeBytes { (rawBuf: UnsafeRawBufferPointer) -> Int32 in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return FS_INVALID }
            return fs_filesql_session_call(handle, base, requestData.count, &outPtr, &outLen)
        }
        defer {
            if let outPtr { fs_filesql_string_free(outPtr) }
        }
        guard rc == FS_OK, let outPtr else {
            throw EngineError(message: WorkbenchLocalization.string("DuckDB FFI 调用失败 (status \(rc))。"))
        }
        let responseData = Data(bytes: outPtr, count: outLen)
        guard let envelope = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any] else {
            throw EngineError(message: WorkbenchLocalization.string("DuckDB 返回无效 JSON。"))
        }
        if (envelope["ok"] as? Bool) != true {
            throw EngineError(
                message: (envelope["error"] as? String) ?? WorkbenchLocalization.string("DuckDB 执行错误。"),
                code: envelope["code"] as? String
            )
        }
        guard var payload = envelope["data"] as? [String: Any] else {
            throw EngineError(message: WorkbenchLocalization.string("DuckDB 未返回有效数据载荷。"))
        }
        payload["engine"] = "duckdb"
        if let rows = payload["rows"] as? [Any] {
            payload["rowCount"] = rows.count
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }
}

/// App-wide persistent Federated DuckDB session coordinator enabling 1-click mounts from
/// Local/SFTP files, S3/OSS Object Storage, API Workbench responses, and SQL/ClickHouse/MongoDB results
/// into a single live DuckDB session for cross-source `JOIN` analytics.
@MainActor
final class FederatedFileSQLCoordinator: ObservableObject {
    static let shared = FederatedFileSQLCoordinator()

    @Published var isPresented = false
    @Published private(set) var mountedTables: [MountedFileSQLTable] = []
    @Published var sql: String = "SELECT * FROM file_1 LIMIT 100;"
    @Published private(set) var result: TabularResult?
    @Published private(set) var columnTypes: [FileSQLColumnMeta] = []
    @Published private(set) var lastElapsedMs: UInt64?
    @Published private(set) var running = false
    @Published var errorMessage: String? {
        didSet { if errorMessage == nil { lastErrorCode = nil } }
    }
    @Published var statusBanner: String?
    /// Machine-readable code of the last failure (e.g. `DUCKDB_PLUGIN_NOT_INSTALLED`).
    @Published private(set) var lastErrorCode: FileSQLPluginErrorCode?
    /// Proactively resolved status of the on-demand `duckdb.fsplugin`; `nil` while checking.
    @Published private(set) var pluginStatus: JDBCDriverStore.Status?
    /// Bumped when the user asks to open the plugin/driver center from the FileSQL sheet.
    @Published private(set) var pluginCenterRequest: PluginCenterRequest?

    struct PluginCenterRequest: Equatable {
        let id = UUID()
        let workspace: ObjectIdentifier?
    }

    /// True when the DuckDB plugin is known to be unavailable (proactive check or NOT_INSTALLED / INVALID code).
    var pluginNeedsInstall: Bool {
        if lastErrorCode?.requiresInstall == true { return true }
        if let pluginStatus { return !pluginStatus.isAvailable }
        return false
    }

    private var engine: DatabaseFileSQLEngine?
    private var statusCheckGeneration = 0

    var activeEngineIfMounted: DatabaseFileSQLEngine? {
        guard !mountedTables.isEmpty, let engine, engine.isOpen else { return nil }
        return engine
    }

    private init() {}

    func ensureEngine() throws -> DatabaseFileSQLEngine {
        if let engine, engine.isOpen {
            return engine
        }
        let fresh = try DatabaseFileSQLEngine()
        self.engine = fresh
        return fresh
    }

    func present() {
        if engine == nil || engine?.isOpen != true {
            do {
                _ = try ensureEngine()
            } catch {
                handleError(error)
            }
        }
        refreshPluginStatus()
        isPresented = true
    }

    /// Re-resolves the DuckDB plugin status in the same order the Rust core does:
    /// `FASTSHELL_DUCKDB_PLUGIN_BIN`, bundled `Contents/Resources/Plugins`, then Application Support.
    func refreshPluginStatus() {
        statusCheckGeneration += 1
        let generation = statusCheckGeneration
        Task {
            let status = await Self.resolvePluginStatus()
            guard generation == statusCheckGeneration else { return }
            pluginStatus = status
            if status.isAvailable, lastErrorCode?.requiresInstall == true {
                errorMessage = nil
            }
        }
    }

    nonisolated static func resolvePluginStatus() async -> JDBCDriverStore.Status {
        if let override = ProcessInfo.processInfo.environment["FASTSHELL_DUCKDB_PLUGIN_BIN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return .bundled
        }
        return (try? await JDBCDriverStore().pluginStatus(.duckdb)) ?? .invalid
    }

    /// Asks the hosting workbench window to reveal the plugin/driver center (database category).
    func requestPluginCenter(from workspace: AnyObject?) {
        pluginCenterRequest = PluginCenterRequest(workspace: workspace.map { ObjectIdentifier($0) })
        isPresented = false
    }

    private func handleError(_ error: Error) {
        guard let engineError = error as? DatabaseFileSQLEngine.EngineError, let code = engineError.pluginCode else {
            errorMessage = error.localizedDescription
            return
        }
        switch code {
        case .notInstalled, .invalid:
            errorMessage = engineError.message
            pluginStatus = code == .invalid ? .invalid : .missing
        case .crashed:
            mountedTables = []
            result = nil
            columnTypes = []
            errorMessage = engineError.message + " " + WorkbenchLocalization.string("DuckDB 插件进程已自动重启，会话中的表已重置，请重新挂载数据源后再查询。")
        }
        lastErrorCode = code
    }

    /// Destroys the active DuckDB session and releases all in-memory tables & staged files.
    func closeAndReleaseSession() {
        engine?.close()
        engine = nil
        mountedTables = []
        result = nil
        columnTypes = []
        lastElapsedMs = nil
        errorMessage = nil
        statusBanner = nil
        sql = "SELECT * FROM file_1 LIMIT 100;"
        isPresented = false
    }

    func mountLocalURLs(_ urls: [URL], sheetName: String? = nil) {
        guard !urls.isEmpty else { return }
        present()
        running = true
        errorMessage = nil
        Task {
            do {
                let eng = try ensureEngine()
                var lastMounted: MountedFileSQLTable?
                for url in urls {
                    let mounted = try await Task.detached(priority: .userInitiated) {
                        try eng.mountFile(
                            at: url,
                            sourceKind: "local",
                            sheetName: sheetName,
                            ownedTempFile: false
                        )
                    }.value
                    lastMounted = mounted
                }
                let all = try await Task.detached(priority: .userInitiated) { try eng.listTables() }.value
                mountedTables = all
                running = false
                if let m = lastMounted {
                    statusBanner = "已挂载表「\(m.tableName)」（别名 \(m.fileAlias) / \(m.shortAlias) · \(m.formatLabel) · \(m.rowCount) 行 · \(m.columns.count) 列）"
                    autoPreviewIfReady(for: m)
                }
            } catch {
                running = false
                handleError(error)
            }
        }
    }

    func switchExcelSheet(for table: MountedFileSQLTable, to sheetName: String) {
        guard let url = table.sourceURL ?? (FileManager.default.fileExists(atPath: table.filePath) ? URL(fileURLWithPath: table.filePath) : nil) else {
            return
        }
        running = true
        errorMessage = nil
        Task {
            do {
                let eng = try ensureEngine()
                let mounted = try await Task.detached(priority: .userInitiated) {
                    try eng.mountFile(
                        at: url,
                        preferredTableName: table.tableName,
                        sourceKind: table.sourceKind,
                        displaySource: table.displaySource,
                        sheetName: sheetName,
                        ownedTempFile: false
                    )
                }.value
                let all = try await Task.detached(priority: .userInitiated) { try eng.listTables() }.value
                mountedTables = all
                running = false
                statusBanner = "已切换工作表至「\(sheetName)」→ 表「\(mounted.tableName)」（\(mounted.rowCount) 行）"
                sql = "SELECT * FROM \"\(mounted.tableName)\" LIMIT 200;"
                executeSQL()
            } catch {
                running = false
                handleError(error)
            }
        }
    }

    func mountStagedRemoteFile(
        stagedURL: URL,
        preferredAlias: String,
        sourceKind: String,
        displaySource: String
    ) {
        present()
        running = true
        errorMessage = nil
        Task {
            do {
                let eng = try ensureEngine()
                let mounted = try await Task.detached(priority: .userInitiated) {
                    try eng.mountFile(
                        at: stagedURL,
                        preferredTableName: preferredAlias,
                        sourceKind: sourceKind,
                        displaySource: displaySource,
                        ownedTempFile: true
                    )
                }.value
                let all = try await Task.detached(priority: .userInitiated) { try eng.listTables() }.value
                mountedTables = all
                running = false
                statusBanner = "已挂载跨源表「\(mounted.tableName)」（\(mounted.sourceBadgeLabel) · 别名 \(mounted.fileAlias) / \(mounted.shortAlias) · \(mounted.rowCount) 行）"
                sql = "SELECT * FROM \"\(mounted.tableName)\" LIMIT 200;"
                executeSQL()
            } catch {
                running = false
                handleError(error)
            }
        }
    }

    func mountAPIResponse(
        requestName: String,
        method: String,
        urlString: String,
        bodyData: Data
    ) {
        present()
        guard let bodyText = String(data: bodyData, encoding: .utf8),
              !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            errorMessage = WorkbenchLocalization.string("当前 API 响应体为空或不是可解析的 UTF-8 JSON / NDJSON 文本。")
            return
        }
        let derivedName = Self.deriveAPITableStem(requestName: requestName, urlString: urlString)
        let display = "\(method) \(urlString.isEmpty ? requestName : String(urlString.prefix(72)))"
        running = true
        errorMessage = nil
        Task {
            do {
                let eng = try ensureEngine()
                let mounted = try await Task.detached(priority: .userInitiated) {
                    try eng.mountAPIJSON(name: derivedName, jsonBody: bodyText, displaySource: display)
                }.value
                let all = try await Task.detached(priority: .userInitiated) { try eng.listTables() }.value
                mountedTables = all
                running = false
                statusBanner = "已将 API 响应挂载为 DuckDB 表「\(mounted.tableName)」（别名 \(mounted.fileAlias) / \(mounted.shortAlias) · \(mounted.rowCount) 行 · \(mounted.columns.count) 列）"
                sql = "SELECT * FROM \"\(mounted.tableName)\" LIMIT 200;"
                executeSQL()
            } catch {
                running = false
                handleError(error)
            }
        }
    }

    func mountDatabaseResult(
        nameHint: String,
        displaySource: String,
        result: TabularResult,
        declaredTypes: [String: String] = [:]
    ) {
        present()
        guard !result.columns.isEmpty else {
            errorMessage = WorkbenchLocalization.string("当前查询结果集没有可挂载的列。")
            return
        }
        running = true
        errorMessage = nil

        Task {
            do {
                let eng = try ensureEngine()
                let mounted = try await Task.detached(priority: .userInitiated) {
                    let colsInput: [(name: String, dataType: String?)] = result.columns.enumerated().map { idx, colName in
                        if let explicit = declaredTypes[colName], !explicit.isEmpty {
                            return (colName, explicit)
                        }
                        var sawNonNull = false
                        var allNumber = true
                        for row in result.rows where idx < row.count {
                            let cell = row[idx]
                            if cell.kind == .null { continue }
                            sawNonNull = true
                            if cell.kind != .number { allNumber = false; break }
                        }
                        return (colName, (sawNonNull && allNumber) ? "NUMERIC" : nil)
                    }

                    let wireRows: [[Any]] = result.rows.map { row in
                        result.columns.indices.map { idx -> Any in
                            guard idx < row.count else { return NSNull() }
                            let cell = row[idx]
                            switch cell.kind {
                            case .null:
                                return NSNull()
                            case .number:
                                if let iv = Int64(cell.value) { return NSNumber(value: iv) }
                                if let dv = Double(cell.value), dv.isFinite { return NSNumber(value: dv) }
                                return cell.value
                            default:
                                let lower = cell.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                if declaredTypes[result.columns[idx]]?.uppercased().contains("BOOL") == true {
                                    if lower == "true" || lower == "t" || lower == "1" { return NSNumber(value: true) }
                                    if lower == "false" || lower == "f" || lower == "0" { return NSNumber(value: false) }
                                }
                                return cell.value
                            }
                        }
                    }

                    return try eng.mountDBResult(
                        name: nameHint,
                        columns: colsInput,
                        rows: wireRows,
                        displaySource: displaySource
                    )
                }.value
                let all = try await Task.detached(priority: .userInitiated) { try eng.listTables() }.value
                mountedTables = all
                running = false
                statusBanner = "已将数据库结果集挂载为 DuckDB 表「\(mounted.tableName)」（别名 \(mounted.fileAlias) / \(mounted.shortAlias) · \(mounted.rowCount) 行）"
                sql = "SELECT * FROM \"\(mounted.tableName)\" LIMIT 200;"
                executeSQL()
            } catch {
                running = false
                handleError(error)
            }
        }
    }

    func mountMongoJSONDocuments(
        collectionName: String,
        displaySource: String,
        prettyJSONDocuments: [String]
    ) {
        present()
        guard !prettyJSONDocuments.isEmpty else {
            errorMessage = WorkbenchLocalization.string("当前 MongoDB 结果为空，无可挂载文档。")
            return
        }
        let joinedArray = "[\n" + prettyJSONDocuments.joined(separator: ",\n") + "\n]"
        let cleanStem = collectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "mongo_docs" : collectionName
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("fastshell-duckdb-mongo", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedFile = stagingDir.appendingPathComponent("\(UUID().uuidString).json")
        do {
            try Data(joinedArray.utf8).write(to: stagedFile, options: .atomic)
            mountStagedRemoteFile(
                stagedURL: stagedFile,
                preferredAlias: "db_\(cleanStem)",
                sourceKind: "db",
                displaySource: displaySource
            )
        } catch {
            handleError(error)
        }
    }

    func unmount(_ table: MountedFileSQLTable) {
        guard let eng = engine, eng.isOpen else { return }
        running = true
        errorMessage = nil
        Task {
            do {
                let remaining = try await Task.detached(priority: .userInitiated) {
                    try eng.unmount(alias: table.tableName)
                }.value
                mountedTables = remaining
                running = false
                statusBanner = "已卸载表「\(table.tableName)」。"
                if remaining.isEmpty {
                    result = nil
                    columnTypes = []
                }
            } catch {
                running = false
                handleError(error)
            }
        }
    }

    func insertCrossJoinTemplate() {
        guard mountedTables.count >= 2 else { return }
        let a = mountedTables[0]
        let b = mountedTables[1]
        let colA = a.columns.first ?? "id"
        let shared = b.columns.first(where: { bCol in
            a.columns.contains(where: { $0.caseInsensitiveCompare(bCol) == .orderedSame })
        })
        let joinLeft = shared ?? colA
        let joinRight = shared ?? (b.columns.first ?? "id")

        var lines = [
            "SELECT a.*, b.*",
            "FROM \"\(a.tableName)\" AS a",
            "JOIN \"\(b.tableName)\" AS b ON a.\"\(joinLeft)\" = b.\"\(joinRight)\""
        ]
        if mountedTables.count >= 3 {
            let c = mountedTables[2]
            let cCol = c.columns.first(where: { cName in
                a.columns.contains(where: { $0.caseInsensitiveCompare(cName) == .orderedSame })
            }) ?? (c.columns.first ?? "id")
            lines.append("LEFT JOIN \"\(c.tableName)\" AS c ON a.\"\(cCol)\" = c.\"\(cCol)\"")
        }
        lines.append("LIMIT 200;")
        sql = lines.joined(separator: "\n")
    }

    func executeSQL(maxRows: Int = 5_000) {
        guard !running else { return }
        let queryText = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !queryText.isEmpty else { return }
        running = true
        errorMessage = nil
        Task {
            do {
                let eng = try ensureEngine()
                let outcome = try await Task.detached(priority: .userInitiated) {
                    try eng.queryOutcome(queryText, maxRows: maxRows)
                }.value
                result = outcome.tabular
                columnTypes = outcome.columnTypes
                mountedTables = outcome.tables
                lastElapsedMs = outcome.elapsedMs
                running = false
                let truncNote = outcome.tabular.truncated ? "（UI 仅预览前 \(outcome.tabular.rows.count) 行，底层聚合零截断）" : ""
                statusBanner = "返回 \(outcome.tabular.rows.count) 行 · \(outcome.elapsedMs) ms\(truncNote)"
            } catch {
                running = false
                handleError(error)
            }
        }
    }

    private func autoPreviewIfReady(for mounted: MountedFileSQLTable) {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "SELECT * FROM file_1 LIMIT 100;" {
            sql = "SELECT * FROM \"\(mounted.tableName)\" LIMIT 200;"
            executeSQL()
        }
    }

    private static func deriveAPITableStem(requestName: String, urlString: String) -> String {
        if let url = URL(string: urlString) {
            let segs = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if let last = segs.last(where: { !$0.allSatisfy(\.isNumber) && $0.count >= 2 }) {
                return last
            }
        }
        let cleanReq = requestName.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanReq.isEmpty ? "response" : cleanReq
    }
}
