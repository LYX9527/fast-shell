import Foundation
import Security
import WorkbenchCore

final class ClickHouseNativeBackend: @unchecked Sendable {
    private struct ColumnMeta {
        let name: String
        let type: String
        let isText: Bool
        let isNumeric: Bool
    }

    private var baseURL: URL?
    var database = "default"
    private var user = ""
    private var password = ""
    private var session: URLSession?
    var objects: [JDBCObject] = []
    private var nextHandle: UInt32 = 1

    var isClosed: Bool { session == nil }

    deinit { close() }

    func open(_ config: JDBCConnection, password: String) throws {
        guard session == nil else { throw JDBCError(localizing: "连接参数无效。") }
        guard config.port > 0, !config.user.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw JDBCError(localizing: "连接参数无效。")
        }
        let isLocal = config.tls == .local
        var customCert: SecCertificate?
        if let caData = config.trustedCA {
            guard config.tls == .verify, (1...JDBCConnection.maximumCABytes).contains(caData.count),
                  let cert = SecCertificateCreateWithData(nil, caData as CFData) else {
                throw JDBCError(localizing: "自定义 CA 无效或不可用。请选择未过期的签发 CA 证书，而非服务器证书或私钥。")
            }
            customCert = cert
        }

        let scheme = isLocal ? "http" : "https"
        let hostPart = config.host.contains(":") ? "[\(config.host)]" : config.host
        guard let url = URL(string: "\(scheme)://\(hostPart):\(config.port)/") else {
            throw JDBCError(localizing: "ClickHouse 连接地址无效。")
        }

        let urlCfg = URLSessionConfiguration.ephemeral
        urlCfg.tlsMinimumSupportedProtocolVersion = .TLSv12
        urlCfg.httpShouldSetCookies = false
        urlCfg.httpCookieStorage = nil
        urlCfg.urlCredentialStorage = nil
        urlCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        urlCfg.timeoutIntervalForRequest = 20
        urlCfg.timeoutIntervalForResource = 25

        let expectedHost = config.tlsServerName?.isEmpty == false ? config.tlsServerName! : config.host
        let delegate = ClickHouseSessionDelegate(
            tlsMode: config.tls,
            expectedHost: expectedHost,
            customCA: customCert
        )
        let urlSession = URLSession(configuration: urlCfg, delegate: delegate, delegateQueue: nil)

        self.baseURL = url
        self.database = config.database.isEmpty ? "default" : config.database
        self.user = config.user
        self.password = password
        self.session = urlSession

        do {
            _ = try queryTabular("SELECT 1", seconds: 10, maxRows: 1)
        } catch {
            close()
            throw error
        }
    }

    func close() {
        objects.removeAll()
        if let active = session {
            session = nil
            active.invalidateAndCancel()
        }
    }

    func listDatabases() throws -> [String] {
        let res = try queryTabular("SHOW DATABASES", seconds: 15, maxRows: 16_000)
        return res.rows.compactMap { $0.first?.value }.filter { !$0.isEmpty }
    }

    func listRelations() throws -> [JDBCObject] {
        let dbLiteral = Self.sqlLiteral(database)
        let res = try queryTabular("""
            SELECT database, '', name,
                   multiIf(engine = 'MaterializedView', 'MATERIALIZED VIEW', endsWith(engine, 'View'), 'VIEW', 'TABLE'),
                   comment
            FROM system.tables
            WHERE database = \(dbLiteral)
            ORDER BY name
            LIMIT 16000
            """, seconds: 15, maxRows: 16_000)
        var items: [JDBCObject] = []
        items.reserveCapacity(res.rows.count)
        for r in res.rows where r.count >= 5 {
            let id = nextHandle
            nextHandle &+= 1
            if nextHandle == 0 { nextHandle = 1 }
            let cleanComment = r[4].value.split(whereSeparator: { $0.isNewline || $0.isWhitespace }).joined(separator: " ")
            let capped = String(decoding: cleanComment.utf8.prefix(512), as: UTF8.self)
            items.append(JDBCObject(id: id, catalog: r[0].value, schema: "", name: r[2].value, type: r[3].value, comment: capped))
        }
        self.objects = items
        return items
    }

    private func requireObject(_ id: UInt32) throws -> JDBCObject {
        guard let obj = objects.first(where: { $0.id == id }) else {
            throw JDBCError(localizing: "该表或视图不再可用。请刷新左侧对象树。")
        }
        return obj
    }

    func columns(of id: UInt32) throws -> TabularResult {
        let obj = try requireObject(id)
        let cat = obj.catalog.isEmpty ? database : obj.catalog
        let raw = try queryTabular("""
            SELECT name, type,
                   if(startsWith(type, 'Nullable(') OR startsWith(type, 'LowCardinality(Nullable('), 'YES', 'NO'),
                   toString(position), comment
            FROM system.columns
            WHERE database = \(Self.sqlLiteral(cat)) AND table = \(Self.sqlLiteral(obj.name))
            ORDER BY position
            LIMIT 500
            """, seconds: 15, maxRows: 500)
        let rows: [[TabularCell]] = raw.rows.map { r in
            [
                TabularCell(kind: .text, value: r[0].value),
                TabularCell(kind: .text, value: r[1].value),
                TabularCell(kind: .text, value: r[2].value),
                TabularCell(kind: .number, value: r[3].value),
                r[4].value.utf8.count > 4096 ? TabularCell(kind: .oversized, value: "") : TabularCell(kind: .text, value: r[4].value)
            ]
        }
        return TabularResult(columns: ["Name", "Type", "Nullable", "Position", "Comment"],
                             rows: rows, truncated: raw.truncated, updates: -1)
    }

    func definition(of id: UInt32) throws -> JDBCDDL {
        let obj = try requireObject(id)
        let cat = obj.catalog.isEmpty ? database : obj.catalog
        let qualified = "\(Self.quoteIdent(cat)).\(Self.quoteIdent(obj.name))"
        let res = try queryTabular("SHOW CREATE TABLE \(qualified)", seconds: 15, maxRows: 1)
        guard let ddl = res.rows.first?.first?.value, !ddl.isEmpty else {
            throw JDBCError(localizing: "无法读取 ClickHouse 建表语句。")
        }
        let utf8 = Array(ddl.utf8)
        let cap = 64 * 1024
        if utf8.count <= cap {
            return JDBCDDL(approximate: false, truncated: false, text: ddl)
        }
        var len = cap
        while len > 0 && (utf8[len] & 0xc0) == 0x80 { len -= 1 }
        return JDBCDDL(approximate: false, truncated: true, text: String(decoding: utf8[0..<len], as: UTF8.self))
    }

    func executeQuery(_ sql: String) throws -> TabularResult {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw JDBCError(localizing: "请输入 SQL（最多 64 KiB）。") }
        if Self.isTabularQuery(trimmed) {
            return try queryTabular(trimmed, seconds: 22, maxRows: 500)
        }
        try executeNonQuery(trimmed, seconds: 22)
        return TabularResult(columns: [], rows: [], truncated: false, updates: 0)
    }

    func browse(_ id: UInt32, _ options: JDBCTableRequest) throws -> JDBCTablePage {
        let obj = try requireObject(id)
        let cat = obj.catalog.isEmpty ? database : obj.catalog
        let colMeta = try loadTableColumns(database: cat, table: obj.name)
        guard !colMeta.isEmpty else { throw JDBCError(localizing: "无法读取表结构。") }
        let qualified = "\(Self.quoteIdent(cat)).\(Self.quoteIdent(obj.name))"
        let projection = colMeta.map { Self.quoteIdent($0.name) }.joined(separator: ", ")
        var sql = "SELECT \(projection) FROM \(qualified)"

        if !options.filters.isEmpty {
            var clauses: [String] = []
            for f in options.filters {
                guard colMeta.indices.contains(f.column) else {
                    throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
                }
                let col = colMeta[f.column]
                let qcol = Self.quoteIdent(col.name)
                switch f.operation {
                case .isNull: clauses.append("\(qcol) IS NULL")
                case .isNotNull: clauses.append("\(qcol) IS NOT NULL")
                case .contains, .startsWith, .endsWith, .doesNotContain:
                    guard col.isText else {
                        throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
                    }
                    let esc = f.value
                        .replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "%", with: "\\%")
                        .replacingOccurrences(of: "_", with: "\\_")
                    let pat = (f.operation == .startsWith ? "" : "%") + esc + (f.operation == .endsWith ? "" : "%")
                    let op = f.operation == .doesNotContain ? "NOT LIKE" : "LIKE"
                    clauses.append("\(qcol) \(op) \(Self.sqlLiteral(pat))")
                case .between:
                    let l1 = try Self.typedLiteral(col, f.value)
                    let l2 = try Self.typedLiteral(col, f.upperValue)
                    clauses.append("\(qcol) BETWEEN \(l1) AND \(l2)")
                default:
                    let lit = try Self.typedLiteral(col, f.value)
                    let opStr: String = switch f.operation {
                    case .equal: "="
                    case .notEqual: "<>"
                    case .less: "<"
                    case .lessOrEqual: "<="
                    case .greater: ">"
                    case .greaterOrEqual: ">="
                    default: "="
                    }
                    clauses.append("\(qcol) \(opStr) \(lit)")
                }
            }
            sql += " WHERE (" + clauses.joined(separator: options.matchAny ? " OR " : " AND ") + ")"
        }

        if !options.sorts.isEmpty {
            var orderParts: [String] = []
            var seen = Set<Int>()
            for s in options.sorts {
                guard colMeta.indices.contains(s.column) else {
                    throw JDBCError(localizing: "筛选、排序或分页参数无效。")
                }
                if seen.insert(s.column).inserted {
                    orderParts.append("\(Self.quoteIdent(colMeta[s.column].name)) \(s.ascending ? "ASC" : "DESC")")
                }
            }
            if !orderParts.isEmpty {
                sql += " ORDER BY " + orderParts.joined(separator: ", ")
            }
        }

        let displaySQL = sql + " LIMIT \(options.size + 1) OFFSET \(options.offset)"
        let result = try queryTabular(displaySQL, seconds: 35, maxRows: options.size, cellLimit: 1_048_576)
        return JDBCTablePage(snapshot: 0, editable: [], editableCells: [], insertColumns: [],
                             deletableRows: [], sql: displaySQL, result: result)
    }

    private func loadTableColumns(database: String, table: String) throws -> [ColumnMeta] {
        let res = try queryTabular("""
            SELECT name, type FROM system.columns
            WHERE database = \(Self.sqlLiteral(database)) AND table = \(Self.sqlLiteral(table))
            ORDER BY position LIMIT 128
            """, seconds: 12, maxRows: 128)
        return res.rows.map { r in
            let typ = r[1].value
            let base = Self.unwrapType(typ)
            let isText = base.hasPrefix("String") || base.hasPrefix("FixedString") || base.hasPrefix("Enum")
            let isNum = base.hasPrefix("Int") || base.hasPrefix("UInt") || base.hasPrefix("Float") || base.hasPrefix("Decimal")
            return ColumnMeta(name: r[0].value, type: typ, isText: isText, isNumeric: isNum)
        }
    }

    // MARK: - HTTP Transport

    func queryTabular(_ sql: String, seconds: Double, maxRows: Int, cellLimit: Int = JDBCGridLimits.cellBytes) throws -> TabularResult {
        let body = try sendRequest(
            sql: sql,
            queryItems: [
                URLQueryItem(name: "database", value: database),
                URLQueryItem(name: "default_format", value: "JSONCompactStringsEachRowWithNamesAndTypes"),
                URLQueryItem(name: "max_result_rows", value: String(maxRows + 1)),
                URLQueryItem(name: "result_overflow_mode", value: "break")
            ],
            seconds: seconds
        )
        return try Self.parseCompactJSONRows(body, maxRows: maxRows, cellLimit: cellLimit)
    }

    func executeNonQuery(_ sql: String, seconds: Double) throws {
        _ = try sendRequest(
            sql: sql,
            queryItems: [URLQueryItem(name: "database", value: database)],
            seconds: seconds
        )
    }

    private func sendRequest(sql: String, queryItems: [URLQueryItem], seconds: Double) throws -> Data {
        try Task.checkCancellation()
        guard let session, let baseURL else {
            throw JDBCError(localizing: "数据库连接已关闭。请重新打开。")
        }
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        comps.queryItems = queryItems
        guard let targetURL = comps.url else {
            throw JDBCError(localizing: "ClickHouse 请求地址无效。")
        }

        var req = URLRequest(url: targetURL, timeoutInterval: seconds)
        req.httpMethod = "POST"
        req.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(user, forHTTPHeaderField: "X-ClickHouse-User")
        if !password.isEmpty {
            req.setValue(password, forHTTPHeaderField: "X-ClickHouse-Key")
        }
        req.httpBody = Data(sql.utf8)

        let box = ResponseBox()
        let sema = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: req) { data, response, error in
            box.finish(data: data, response: response, error: error)
            sema.signal()
        }
        task.resume()

        let deadline = DispatchTime.now() + seconds
        while true {
            if Task.isCancelled {
                task.cancel()
                throw CancellationError()
            }
            let now = DispatchTime.now()
            if now >= deadline {
                task.cancel()
                throw JDBCError(localizing: "ClickHouse 操作超时。")
            }
            if sema.wait(timeout: min(now + .milliseconds(35), deadline)) == .success {
                break
            }
        }

        try Task.checkCancellation()
        if let err = box.error {
            let classified = Self.classifyURLError(err, activeSession: true)
            if classified.isConnectionLost { close() }
            throw classified
        }
        guard let http = box.response as? HTTPURLResponse, let data = box.data else {
            throw JDBCError(localizing: "无法连接 ClickHouse。请核对 HTTP(S) 端口与服务器状态。")
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw JDBCError(localizing: "ClickHouse 拒绝账号认证或权限不足。请核对用户名和密码。")
            }
            let serverMsg = String(decoding: data.prefix(360), as: UTF8.self)
                .split(whereSeparator: { $0.isNewline }).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            if !serverMsg.isEmpty {
                throw JDBCError(serverMsg)
            }
            throw JDBCError(localizing: "ClickHouse 未执行该操作（HTTP \(http.statusCode)）。")
        }
        if data.count > JDBCGridLimits.replyBytes {
            throw JDBCError(localizing: "结果超过大小上限。请缩小查询范围。")
        }
        return data
    }

    private static func parseCompactJSONRows(_ data: Data, maxRows: Int, cellLimit: Int = JDBCGridLimits.cellBytes) throws -> TabularResult {
        if data.isEmpty {
            return TabularResult(columns: [], rows: [], truncated: false, updates: 0)
        }
        let rawLines = data.split(separator: 10, omittingEmptySubsequences: true)
        guard rawLines.count >= 2 else {
            return TabularResult(columns: [], rows: [], truncated: false, updates: 0)
        }
        guard let names = try? JSONDecoder().decode([String].self, from: Data(rawLines[0])),
              let types = try? JSONDecoder().decode([String].self, from: Data(rawLines[1])),
              names.count == types.count, names.count <= 128 else {
            throw JDBCError(localizing: "ClickHouse 返回了无法解析的结果格式。")
        }

        let isNumericCol: [Bool] = types.map { rawType in
            let base = unwrapType(rawType)
            return base.hasPrefix("Int") || base.hasPrefix("UInt") || base.hasPrefix("Float") || base.hasPrefix("Decimal")
        }

        var budget = JDBCGridLimits.replyBytes - 64
        for name in names {
            budget -= 4 + name.utf8.count
            if budget < 0 { throw JDBCError(localizing: "单行数据超过读取上限。请查询较少的列再试。") }
        }

        var rows: [[TabularCell]] = []
        var truncated = false
        for line in rawLines.dropFirst(2) {
            if rows.count == maxRows {
                truncated = true
                break
            }
            guard let values = try? JSONDecoder().decode([String?].self, from: Data(line)),
                  values.count == names.count else {
                throw JDBCError(localizing: "ClickHouse 行数据格式无效。")
            }
            var row: [TabularCell] = []
            row.reserveCapacity(names.count)
            var overBudget = false
            for (idx, val) in values.enumerated() {
                var cell: TabularCell
                if let val {
                    if val.utf8.count > cellLimit {
                        let utf8 = Array(val.utf8)
                        var cut = min(utf8.count, 65_536)
                        while cut > 0 && (utf8[cut] & 0xc0) == 0x80 { cut -= 1 }
                        let preview = String(decoding: utf8[0..<cut], as: UTF8.self)
                        cell = TabularCell(kind: .oversized, value: preview)
                    } else {
                        cell = TabularCell(kind: isNumericCol[idx] ? .number : .text, value: val)
                    }
                } else {
                    cell = TabularCell(kind: .null, value: "")
                }
                var cost = 5 + cell.value.utf8.count
                if budget - cost < 0 {
                    if rows.isEmpty && budget >= 5 * (names.count - idx) {
                        cell = TabularCell(kind: .oversized, value: "")
                        cost = 5
                    } else if rows.isEmpty {
                        throw JDBCError(localizing: "单行数据超过读取上限。请查询较少的列再试。")
                    } else {
                        truncated = true
                        overBudget = true
                        break
                    }
                }
                budget -= cost
                row.append(cell)
            }
            if overBudget { break }
            rows.append(row)
        }
        return TabularResult(columns: names, rows: rows, truncated: truncated, updates: -1)
    }

    private static func unwrapType(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespaces)
        while true {
            if t.hasPrefix("LowCardinality(") && t.hasSuffix(")") {
                t = String(t.dropFirst("LowCardinality(".count).dropLast())
            } else if t.hasPrefix("Nullable(") && t.hasSuffix(")") {
                t = String(t.dropFirst("Nullable(".count).dropLast())
            } else {
                return t
            }
        }
    }

    static func quoteIdent(_ ident: String) -> String {
        "`" + ident.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "`", with: "\\`") + "`"
    }

    static func sqlLiteral(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    private static func typedLiteral(_ col: ColumnMeta, _ text: String) throws -> String {
        if col.isNumeric {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, Double(trimmed)?.isFinite == true || Int64(trimmed) != nil || UInt64(trimmed) != nil else {
                throw JDBCError(localizing: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。")
            }
            return trimmed
        }
        return sqlLiteral(text)
    }

    static func isTabularQuery(_ sql: String) -> Bool {
        var s = sql[...]
        while true {
            s = s.drop(while: \.isWhitespace)
            if s.hasPrefix("--") {
                if let nl = s.firstIndex(of: "\n") { s = s[s.index(after: nl)...]; continue }
                return true
            }
            if s.hasPrefix("/*") {
                if let end = s.range(of: "*/") { s = s[end.upperBound...]; continue }
                return false
            }
            break
        }
        let prefix = String(s.prefix(12)).uppercased()
        for kw in ["SELECT", "WITH", "SHOW", "DESC", "DESCRIBE", "EXPLAIN", "EXISTS"] {
            if prefix.hasPrefix(kw) {
                let after = prefix.dropFirst(kw.count)
                if after.isEmpty || !after.first!.isLetter { return true }
            }
        }
        return false
    }

    private static func classifyURLError(_ error: Error, activeSession: Bool = false) -> JDBCError {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return JDBCError(localizing: "ClickHouse 操作超时。")
            case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected:
                return JDBCError(localizing: "TLS 证书验证失败。请检查签发 CA、证书有效期，以及证书是否与连接的主机名或 IP 匹配。")
            case NSURLErrorSecureConnectionFailed:
                return JDBCError(localizing: "TLS 握手失败。请检查服务器是否支持兼容的 TLS 协议和加密套件。")
            case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                let detail = ns.localizedDescription
                return JDBCError(localizing: "ClickHouse 连接已断开：\(detail)", isConnectionLost: activeSession)
            default:
                break
            }
        }
        return JDBCError(localizing: "无法连接 ClickHouse：\(error.localizedDescription)", isConnectionLost: activeSession)
    }
}

private final class ResponseBox: @unchecked Sendable {
    var data: Data?
    var response: URLResponse?
    var error: Error?
    func finish(data: Data?, response: URLResponse?, error: Error?) {
        self.data = data
        self.response = response
        self.error = error
    }
}

private final class ClickHouseSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let tlsMode: JDBCTLS
    private let expectedHost: String
    private let customCA: SecCertificate?

    init(tlsMode: JDBCTLS, expectedHost: String, customCA: SecCertificate?) {
        self.tlsMode = tlsMode
        self.expectedHost = expectedHost
        self.customCA = customCA
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Never follow redirects when sending database credentials.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if tlsMode == .automatic && customCA == nil {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let policy = SecPolicyCreateSSL(true, expectedHost as CFString)
        SecTrustSetPolicies(trust, policy)
        if let customCA {
            SecTrustSetAnchorCertificates(trust, [customCA] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
