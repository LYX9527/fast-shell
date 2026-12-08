import CryptoKit
import Foundation

// MARK: - PostgreSQL Wire Protocol v3 Connection (Trust / Cleartext / MD5 / SCRAM-SHA-256)

struct PGColumnMeta: Sendable {
    let name: String
    let typeOID: UInt32
}

struct PGQueryResult: Sendable {
    let columns: [PGColumnMeta]
    let rows: [[String?]]
    let commandTag: String

    var affectedRows: Int {
        // Tags like "INSERT 0 2" or "DELETE 3" put row count in the last whitespace-delimited token.
        guard let last = commandTag.split(separator: " ").last, let n = Int(last) else { return 0 }
        return n
    }
}

actor PGWireConnection {
    private let transport: any PGWireTransport
    private let maxMessageBytes = 32 * 1024 * 1024
    private var querying = false
    private var closed = false

    init(transport: any PGWireTransport) {
        self.transport = transport
    }

    func startup(user: String, database: String, password: String) async throws {
        try await withDeadline { try await self.authenticate(user: user, database: database, password: password) }
    }

    private func authenticate(user: String, database: String, password: String) async throws {
        var payload = Data()
        payload.appendBigEndian(UInt32(196_608)) // Protocol 3.0
        payload.appendCString("user")
        payload.appendCString(user)
        payload.appendCString("database")
        payload.appendCString(database)
        payload.appendCString("client_encoding")
        payload.appendCString("UTF8")
        payload.appendCString("application_name")
        payload.appendCString("FastShell")
        payload.append(0)

        var packet = Data()
        packet.appendBigEndian(UInt32(payload.count + 4))
        packet.append(payload)
        try await transport.send(packet)

        var scram: PGSCRAMState?

        while true {
            let (tag, body) = try await readMessage()
            switch tag {
            case 0x52: // 'R' Authentication
                guard body.count >= 4 else { throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 认证响应格式无效。")) }
                let authType = body.readBigEndianUInt32(at: 0)
                switch authType {
                case 0: // AuthenticationOk
                    break
                case 3: // CleartextPassword
                    try await sendPasswordMessage(password)
                case 5: // MD5Password
                    guard body.count >= 8 else { throw VectorDBError(WorkbenchLocalization.string("PostgreSQL MD5 盐值无效。")) }
                    let salt = Data(body[4..<8])
                    try await sendPasswordMessage(Self.md5Password(user: user, password: password, salt: salt))
                case 10: // SASL
                    let mechanisms = Self.parseNullTerminatedStrings(body.dropFirst(4))
                    guard mechanisms.contains("SCRAM-SHA-256") else {
                        throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 服务端要求的 SASL 认证方式不受支持（\(mechanisms.joined(separator: ", "))）。"))
                    }
                    let state = PGSCRAMState(password: password)
                    scram = state
                    try await sendSASLInitialResponse(mechanism: "SCRAM-SHA-256", initialData: state.clientFirstMessage)
                case 11: // SASLContinue
                    guard var state = scram else { throw VectorDBError(WorkbenchLocalization.string("收到意外的 SCRAM-SHA-256 续传消息。")) }
                    let serverFirst = String(decoding: body.dropFirst(4), as: UTF8.self)
                    let clientFinal = try state.processServerFirst(serverFirst)
                    scram = state
                    try await sendSASLResponse(clientFinal)
                case 12: // SASLFinal
                    guard let state = scram else { throw VectorDBError(WorkbenchLocalization.string("收到意外的 SCRAM-SHA-256 终结消息。")) }
                    let serverFinal = String(decoding: body.dropFirst(4), as: UTF8.self)
                    try state.verifyServerFinal(serverFinal)
                default:
                    throw VectorDBError(WorkbenchLocalization.string("不支持的 PostgreSQL 认证类型（code \(authType)）。"))
                }
            case 0x5A: // 'Z' ReadyForQuery
                return
            case 0x45: // 'E' ErrorResponse
                throw Self.parseError(body)
            case 0x53, 0x4B, 0x4E: // ParameterStatus, BackendKeyData, NoticeResponse
                continue
            default:
                continue
            }
        }
    }

    func query(_ sql: String) async throws -> PGQueryResult {
        try await execute(sql, readOnly: false)
    }

    func queryReadOnly(_ sql: String) async throws -> PGQueryResult {
        try await execute(sql, readOnly: true)
    }

    private func execute(_ sql: String, readOnly: Bool) async throws -> PGQueryResult {
        guard !closed, !querying else { throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 连接已关闭或正忙。")) }
        guard !sql.utf8.contains(0) else { throw VectorDBError(WorkbenchLocalization.string("SQL 包含不支持的空字符。")) }
        querying = true
        defer { querying = false }
        return try await withDeadline {
            if !readOnly { return try await self.runQuery(sql) }
            _ = try await self.runQuery("BEGIN READ ONLY")
            do {
                let result = try await self.runQuery(sql, singleStatement: true)
                _ = try await self.runQuery("ROLLBACK")
                return result
            } catch {
                _ = try? await self.runQuery("ROLLBACK")
                throw error
            }
        }
    }

    private func withDeadline<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        let transport = self.transport
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            await transport.close()
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler(operation: operation, onCancel: {
            Task { await transport.close() }
        })
    }

    private func runQuery(_ sql: String, singleStatement: Bool = false) async throws -> PGQueryResult {
        if singleStatement {
            // Extended query protocol permits only one statement per Parse message.
            var parse = Data([0]) // unnamed statement
            parse.appendCString(sql)
            parse.append(contentsOf: [0, 0]) // infer parameter types
            var wire = Self.frontendMessage(tag: 0x50, body: parse) // Parse
            wire.append(Self.frontendMessage(tag: 0x42, body: Data(repeating: 0, count: 8))) // Bind
            wire.append(Self.frontendMessage(tag: 0x44, body: Data([0x50, 0]))) // Describe portal
            wire.append(Self.frontendMessage(tag: 0x45, body: Data(repeating: 0, count: 5))) // Execute
            wire.append(Self.frontendMessage(tag: 0x53, body: Data())) // Sync
            try await transport.send(wire)
        } else {
            var body = Data()
            body.appendCString(sql)
            try await sendFrontendMessage(tag: 0x51, body: body)
        }

        var columns: [PGColumnMeta] = []
        var rows: [[String?]] = []
        var commandTag = ""
        var serverError: VectorDBError?
        var receivedBytes = 0

        while true {
            let (tag, msg) = try await readMessage()
            receivedBytes += msg.count + 5
            guard receivedBytes <= maxMessageBytes else {
                await close()
                throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 响应超过 32 MiB，请缩小返回条数或关闭向量列。"))
            }
            switch tag {
            case 0x54: // 'T' RowDescription
                columns = Self.parseRowDescription(msg)
            case 0x44: // 'D' DataRow
                rows.append(Self.parseDataRow(msg))
            case 0x43: // 'C' CommandComplete
                commandTag = Self.readCString(msg, at: 0).text
            case 0x45: // 'E' ErrorResponse
                serverError = Self.parseError(msg)
            case 0x5A: // 'Z' ReadyForQuery
                if let serverError { throw serverError }
                return PGQueryResult(columns: columns, rows: rows, commandTag: commandTag)
            case 0x49, 0x4E, 0x53, 0x41: // EmptyQuery, Notice, ParameterStatus, Notification
                continue
            default:
                continue
            }
        }
    }

    func close() async {
        guard !closed else { return }
        closed = true
        await transport.close()
    }

    // MARK: - Wire Framing

    private func sendPasswordMessage(_ secret: String) async throws {
        var body = Data()
        body.appendCString(secret)
        try await sendFrontendMessage(tag: 0x70, body: body) // 'p'
    }

    private func sendSASLInitialResponse(mechanism: String, initialData: String) async throws {
        let initialBytes = Data(initialData.utf8)
        var body = Data()
        body.appendCString(mechanism)
        body.appendBigEndian(UInt32(initialBytes.count))
        body.append(initialBytes)
        try await sendFrontendMessage(tag: 0x70, body: body) // 'p'
    }

    private func sendSASLResponse(_ response: String) async throws {
        try await sendFrontendMessage(tag: 0x70, body: Data(response.utf8)) // 'p'
    }

    private func sendFrontendMessage(tag: UInt8, body: Data) async throws {
        try await transport.send(Self.frontendMessage(tag: tag, body: body))
    }

    private static func frontendMessage(tag: UInt8, body: Data) -> Data {
        var packet = Data(capacity: 5 + body.count)
        packet.append(tag)
        packet.appendBigEndian(UInt32(body.count + 4))
        packet.append(body)
        return packet
    }

    private func readMessage() async throws -> (UInt8, Data) {
        let header = try await transport.receive(exact: 5)
        let tag = header[0]
        let length = Int(header.readBigEndianUInt32(at: 1))
        guard length >= 4, length <= maxMessageBytes else {
            throw VectorDBError(WorkbenchLocalization.string("PostgreSQL 协议消息长度异常（\(length) 字节）。"))
        }
        let bodyLength = length - 4
        let body = bodyLength > 0 ? try await transport.receive(exact: bodyLength) : Data()
        return (tag, body)
    }

    // MARK: - Message Decoders & Auth Helpers

    static func md5Password(user: String, password: String, salt: Data) -> String {
        let inner = Insecure.MD5.hash(data: Data((password + user).utf8))
            .map { String(format: "%02x", $0) }.joined()
        var outerInput = Data(inner.utf8)
        outerInput.append(salt)
        let outer = Insecure.MD5.hash(data: outerInput)
            .map { String(format: "%02x", $0) }.joined()
        return "md5" + outer
    }

    private static func parseRowDescription(_ data: Data) -> [PGColumnMeta] {
        guard data.count >= 2 else { return [] }
        let count = Int(data.readBigEndianUInt16(at: 0))
        var offset = 2
        var result: [PGColumnMeta] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            let (name, next) = readCString(data, at: offset)
            offset = next
            guard offset + 18 <= data.count else { break }
            // tableOID (4), attrNum (2), typeOID (4), typeSize (2), typeMod (4), format (2)
            let typeOID = data.readBigEndianUInt32(at: offset + 6)
            offset += 18
            result.append(PGColumnMeta(name: name, typeOID: typeOID))
        }
        return result
    }

    private static func parseDataRow(_ data: Data) -> [String?] {
        guard data.count >= 2 else { return [] }
        let count = Int(data.readBigEndianUInt16(at: 0))
        var offset = 2
        var values: [String?] = []
        values.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 4 <= data.count else { break }
            let rawLen = Int32(bitPattern: data.readBigEndianUInt32(at: offset))
            offset += 4
            if rawLen < 0 {
                values.append(nil)
            } else {
                let len = Int(rawLen)
                guard offset + len <= data.count else { break }
                let slice = data[offset..<(offset + len)]
                values.append(String(decoding: slice, as: UTF8.self))
                offset += len
            }
        }
        return values
    }

    private static func parseError(_ data: Data) -> VectorDBError {
        var fields: [UInt8: String] = [:]
        var offset = 0
        while offset < data.count {
            let code = data[offset]
            offset += 1
            if code == 0 { break }
            let (text, next) = readCString(data, at: offset)
            fields[code] = text
            offset = next
        }
        let message = fields[0x4D] ?? WorkbenchLocalization.string("PostgreSQL 执行失败。") // 'M'
        let sqlState = fields[0x43] // 'C'
        let detail = fields[0x44]   // 'D'
        var full = sqlState.map { "PostgreSQL (\($0))：\(message)" } ?? "PostgreSQL：\(message)"
        if let detail, !detail.isEmpty { full += "（\(detail)）" }
        return VectorDBError(full)
    }

    private static func readCString(_ data: Data, at start: Int) -> (text: String, next: Int) {
        var idx = start
        while idx < data.count && data[idx] != 0 { idx += 1 }
        let text = String(decoding: data[start..<idx], as: UTF8.self)
        return (text, min(data.count, idx + 1))
    }

    private static func parseNullTerminatedStrings(_ slice: Data.SubSequence) -> [String] {
        var out: [String] = []
        let bytes = Data(slice)
        var offset = 0
        while offset < bytes.count {
            if bytes[offset] == 0 { break }
            let (text, next) = readCString(bytes, at: offset)
            if !text.isEmpty { out.append(text) }
            offset = next
        }
        return out
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func appendCString(_ string: String) {
        append(contentsOf: string.utf8)
        append(0)
    }

    func readBigEndianUInt16(at offset: Int) -> UInt16 {
        (UInt16(self[offset]) << 8) | UInt16(self[offset + 1])
    }

    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
    }
}
