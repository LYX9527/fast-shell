import Foundation

/// Owns one protocol lane on a pooled native plugin worker. Access is confined to the session actor.
struct JDBCTransport {
    private let launch: JDBCLaunch
    private var lease: JDBCWorkerPool.Lease?

    init(_ launch: JDBCLaunch) { self.launch = launch }

    var engine: JDBCEngine { launch.engine }
    var closed: Bool { lease?.worker.isRunning != true }
    mutating func start() throws { lease = try JDBCWorkerPool.shared.acquire(launch) }
    mutating func close() { lease = nil }

    mutating func exchange(_ op: UInt8, _ body: JDBCWire = JDBCWire(), seconds: Double? = nil) throws -> JDBCWire {
        guard let lease else {
            throw JDBCError(localizing: "数据库连接已断开，请重新连接。", isConnectionLost: true)
        }
        var reply: JDBCWire
        let status: UInt8
        let nonDestructive = [5, 27, 29, 30, 31, 32, 33, 35, 36].contains(op)
        let defaultSeconds: Double = switch op {
        case 29, 30, 31: 1800
        case 5, 27: 65
        case 9: 45
        default: 30
        }
        let effectiveSeconds = seconds ?? defaultSeconds
        do {
            let limit = [4, 5, 9, 27, 30, 32, 33, 35, 36].contains(op) ? JDBCGridLimits.replyBytes : 1024 * 1024
            reply = try lease.worker.exchange(session: lease.id, operation: op, payload: body.data,
                                              seconds: effectiveSeconds, replyLimit: limit,
                                              nonDestructiveCancel: nonDestructive)
            status = try reply.integer()
        } catch JDBCWorkerProcess.Admission.busy {
            throw JDBCError(localizing: "数据库插件进程繁忙。请稍后重试。")
        } catch is CancellationError where nonDestructive {
            throw CancellationError()
        } catch {
            close()
            if error is CancellationError {
                throw JDBCError(localizing: "已取消。为避免重放请求，数据库连接已关闭。", isConnectionLost: true)
            }
            if let jdbcErr = error as? JDBCError {
                throw JDBCError(jdbcErr.errorDescription ?? "数据库连接已中断。", isConnectionLost: op != 1)
            }
            throw error
        }
        guard status != 0 else { return reply }
        if status == 23 {
            if nonDestructive && Task.isCancelled { throw CancellationError() }
            let lostDetail = (try? reply.text(atMost: 512)) ?? ""
            close()
            if !lostDetail.isEmpty {
                throw JDBCError(localizing: "数据库连接已中断：\(lostDetail)", isConnectionLost: true)
            }
            throw JDBCError(localizing: "数据库连接已中断，请检查网络或服务器状态后重新连接。", isConnectionLost: true)
        }
        let state = (try? reply.text()) ?? ""
        let vendorCode: Int32? = try? reply.integer()
        let detail = (try? reply.text(atMost: 512)) ?? ""
        let sqlState = state.isEmpty ? "" : " (SQLSTATE \(state))"
        if status == 4, !detail.isEmpty {
            let rejectedEdit = op == 11 || op == 24
            throw JDBCError("\(detail)\(sqlState)", requiresEditRefresh: rejectedEdit)
        }
        if status == 3, !detail.isEmpty {
            if state.hasPrefix("28") {
                throw JDBCError(localizing: "服务器拒绝账号认证\(sqlState)：\(detail)")
            }
            throw JDBCError(localizing: "无法连接数据库\(sqlState)：\(detail)")
        }
        let message: LocalizedStringResource = switch status {
        case 1: "数据库请求无效。"
        case 2: "数据库插件无法加载，请检查插件安装状态。"
        case 3 where launch.engine == .mysql && vendorCode == 3159:
            "服务器要求加密连接。请检查服务器是否提供 TLS。"
        case 3 where launch.engine == .mysql && vendorCode == 1130:
            "MySQL 拒绝了当前客户端地址。请核对账户允许连接的来源。"
        case 3 where state.hasPrefix("28"):
            "服务器拒绝账号认证\(sqlState)。请核对用户名、密码，以及该账号是否允许从此客户端连接。"
        case 3: "无法连接数据库\(sqlState)。请核对地址和端口，以及服务器是否可达。"
        case 4: "数据库未执行该操作\(sqlState)。请检查 SQL 和账户权限。"
        case 5: "结果超过大小上限。请缩小查询范围。"
        case 6: "数据库操作超时。"
        case 7: "当前只读模式仅支持 SELECT 或只读 WITH 查询。可在顶部切换为读写模式后重试。"
        case 8: "此数据库对象不能显示建表或建视图语句。"
        case 9: "自定义 CA 无效或不可用。请选择未过期的签发 CA 证书，而非服务器证书或私钥。"
        case 10: "TLS 证书验证失败。请检查签发 CA、证书有效期，以及证书是否与连接的主机名或 IP 匹配。"
        case 11: "TLS 握手失败。请检查服务器是否支持兼容的 TLS 协议和加密套件。"
        case 12: "此 MySQL 账号在未加密连接上需要服务器公钥，FastShell 不会自动信任远程公钥。请让服务器提供 TLS，或使用配置了兼容认证的账号。"
        case 13: "未写入数据库：无法确认可更新的原始行。"
        case 14 where op == 12 || op == 13: "新增未提交：值无法原样写入，或表结构已改变。请核对字段后重试。"
        case 14 where op == 14 || op == 15: "所选行或表结构已改变，删除未提交。请刷新后重新选择。"
        case 14: "数据在读取后已改变，更新未提交。请刷新后再试。"
        case 15: "筛选或编辑值与字段类型不匹配。请核对输入和运算符。"
        case 16 where (12...15).contains(op): "这次行操作的预览或数据已过期，未写入。请刷新后重试。"
        case 16: "这次编辑的数据已过期，未写入。可先复制新值，再刷新数据重试。"
        case 17: "无法安全执行此行操作。请刷新数据；视图、只读表或无法核对原值的行不支持此操作。"
        case 18: "请填写所有必填字段，并确认不允许为空的字段没有设为 NULL。"
        case 19 where op == 10 || op == 11: "数据库转换后的值超过 4 MiB，未更新。"
        case 19: "单行数据超过读取上限。请查询较少的列再试。"
        case 20: "原值匹配到多行，未保存。"
        case 21: "新值与另一行冲突，未保存。"
        case 22: "数据库插件进程繁忙。请稍后重试。"
        default: "数据库插件返回未知状态。"
        }
        let rejectedEdit = op == 11 && (status == 4 || status == 6)
        throw JDBCError(localizing: message, requiresEditRefresh: status == 14 || status == 16 || rejectedEdit)
    }
}

struct JDBCWire: Sendable {
    static let invalid = JDBCError(localizing: "数据库插件返回了无效数据。")
    var data = Data()
    private var start = 0

    init(data: Data = Data()) { self.data = data }
    mutating func integer<T: FixedWidthInteger>(_ x: T) {
        var value = x.bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
    mutating func integer<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard data.count - start >= size else { throw Self.invalid }
        defer { start += size }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in T(bigEndian: raw.loadUnaligned(fromByteOffset: start, as: T.self)) }
    }
    mutating func text(_ value: String) {
        integer(UInt32(value.utf8.count))
        data.append(contentsOf: value.utf8)
    }
    mutating func text(atMost max: Int = .max) throws -> String {
        let bytes = try count(atMost: min(max, data.count - start))
        guard bytes <= data.count - start, let text = String(data: data[start..<(start + bytes)], encoding: .utf8) else { throw Self.invalid }
        start += bytes
        return text
    }
    mutating func count(atMost max: Int) throws -> Int {
        let size: UInt32 = try integer()
        guard size <= max else { throw Self.invalid }
        return Int(size)
    }
    mutating func boolean() throws -> Bool {
        let value: UInt8 = try integer()
        guard value <= 1 else { throw Self.invalid }
        return value != 0
    }
    func end() throws { guard start == data.count else { throw Self.invalid } }
}
