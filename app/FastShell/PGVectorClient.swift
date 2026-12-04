import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

// MARK: - Transport Abstraction (Testable + Native Network.framework STARTTLS)

protocol PGWireTransport: Sendable {
    func send(_ data: Data) async throws
    func receive(exact count: Int) async throws -> Data
    func close() async
}

/// Network.framework framer that performs PostgreSQL's 8-byte `SSLRequest` / 1-byte `'S'`
/// handshake directly below `NWProtocolTLS` before TLS ClientHello begins.
private final class PGSSLUpgradeFramer: NWProtocolFramerImplementation {
    static let label = "FastShellPGSSLUpgrade"
    static let definition = NWProtocolFramer.Definition(implementation: PGSSLUpgradeFramer.self)

    private var upgraded = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        // PostgreSQL SSLRequest: Int32(8), Int32(80877103 = 0x04d2162f)
        framer.writeOutput(data: Data([0x00, 0x00, 0x00, 0x08, 0x04, 0xd2, 0x16, 0x2f]))
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        if upgraded {
            framer.passThroughInput()
            return 0
        }
        var reply: UInt8 = 0
        let parsed = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1) { buffer, _ in
            guard let buffer, !buffer.isEmpty else { return 0 }
            reply = buffer[0]
            return 1
        }
        guard parsed else { return 1 }
        if reply == 0x53 { // 'S' — server accepts SSL
            upgraded = true
            framer.passThroughInput()
            framer.passThroughOutput()
            framer.markReady()
            return 0
        }
        // 'N' (0x4e) or unexpected byte — server declined SSL
        framer.markFailed(error: .posix(.EPROTO))
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                      messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

/// Native TCP / STARTTLS transport over Apple's `Network.framework`.
private actor NWPGWireTransport: PGWireTransport {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var closed = false

    init(host: String, port: UInt16, scheme: VectorDBProfile.Scheme, trustedCA: Data?) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw VectorDBError("无效的 PostgreSQL 端口：\(port)。")
        }
        let queue = DispatchQueue(label: "com.fastshell.vectordb.pgwire", qos: .userInitiated)
        self.queue = queue

        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 20
        tcp.enableKeepalive = true

        let parameters = NWParameters(tls: nil, tcp: tcp)
        if scheme.isTLS {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
            let caData = trustedCA
            let insecure = scheme == .httpsInsecure
            let expectedHost = host
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, secTrust, complete in
                if insecure {
                    complete(true)
                    return
                }
                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, expectedHost as CFString)
                SecTrustSetPolicies(trust, policy)
                if let caData {
                    guard let cert = SecCertificateCreateWithData(nil, caData as CFData) else {
                        complete(false)
                        return
                    }
                    SecTrustSetAnchorCertificates(trust, [cert] as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trust, true)
                }
                var error: CFError?
                complete(SecTrustEvaluateWithError(trust, &error))
            }, queue)

            // Stack order in applicationProtocols is top-to-bottom: TLS sits above the SSLRequest framer.
            let sslUpgrade = NWProtocolFramer.Options(definition: PGSSLUpgradeFramer.definition)
            parameters.defaultProtocolStack.applicationProtocols.insert(sslUpgrade, at: 0)
            parameters.defaultProtocolStack.applicationProtocols.insert(tls, at: 0)
        }

        self.connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
    }

    func connect() async throws {
        let conn = connection
        let q = queue
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            conn.cancel()
        }
        defer { timeout.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var fired = false
                func run(_ body: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !fired else { return }
                    fired = true
                    body()
                }
            }
            let once = Once()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case let .failed(error), let .waiting(error):
                    once.run { continuation.resume(throwing: Self.describeNetworkError(error)) }
                    conn.cancel()
                case .cancelled:
                    once.run { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            conn.start(queue: q)
            }
        } onCancel: {
            conn.cancel()
        }
    }

    func send(_ data: Data) async throws {
        guard !closed else { throw VectorDBError("PostgreSQL 连接已关闭。") }
        let conn = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: Self.describeNetworkError(error))
                } else {
                    continuation.resume()
                }
            })
        }
    }

    func receive(exact count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        while buffer.count < count {
            guard !closed else { throw VectorDBError("PostgreSQL 连接已中断。") }
            let needed = max(4096, count - buffer.count)
            let chunk = try await receiveChunk(maxLength: min(needed, 65_536))
            if chunk.isEmpty {
                throw VectorDBError("PostgreSQL 服务器提前关闭了连接。")
            }
            buffer.append(chunk)
        }
        let slice = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return slice
    }

    func close() async {
        guard !closed else { return }
        closed = true
        connection.cancel()
        buffer.removeAll(keepingCapacity: false)
    }

    private func receiveChunk(maxLength: Int) async throws -> Data {
        let conn = connection
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { content, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: Self.describeNetworkError(error))
                } else if let content, !content.isEmpty {
                    continuation.resume(returning: content)
                } else if isComplete {
                    continuation.resume(returning: Data())
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    private static func describeNetworkError(_ error: NWError) -> VectorDBError {
        switch error {
        case .posix(.EPROTO):
            return VectorDBError("PostgreSQL 服务器未启用 SSL/TLS。请切换为「明文 TCP」或在服务端开启 SSL。")
        case .posix(.ECONNREFUSED):
            return VectorDBError("无法连接到 PostgreSQL 服务器（连接被拒绝）。请确认主机、端口（默认 5432）与服务状态。")
        case .posix(.ETIMEDOUT):
            return VectorDBError("连接 PostgreSQL 超时。")
        case .tls:
            return VectorDBError("PostgreSQL TLS 握手或证书校验失败。如使用自签名证书，请导入 CA 或切换为忽略证书校验。")
        case .dns:
            return VectorDBError("无法解析 PostgreSQL 主机名。")
        default:
            return VectorDBError("PostgreSQL 网络错误：\(error.localizedDescription)")
        }
    }
}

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
                guard body.count >= 4 else { throw VectorDBError("PostgreSQL 认证响应格式无效。") }
                let authType = body.readBigEndianUInt32(at: 0)
                switch authType {
                case 0: // AuthenticationOk
                    break
                case 3: // CleartextPassword
                    try await sendPasswordMessage(password)
                case 5: // MD5Password
                    guard body.count >= 8 else { throw VectorDBError("PostgreSQL MD5 盐值无效。") }
                    let salt = Data(body[4..<8])
                    try await sendPasswordMessage(Self.md5Password(user: user, password: password, salt: salt))
                case 10: // SASL
                    let mechanisms = Self.parseNullTerminatedStrings(body.dropFirst(4))
                    guard mechanisms.contains("SCRAM-SHA-256") else {
                        throw VectorDBError("PostgreSQL 服务端要求的 SASL 认证方式不受支持（\(mechanisms.joined(separator: ", "))）。")
                    }
                    let state = PGSCRAMState(password: password)
                    scram = state
                    try await sendSASLInitialResponse(mechanism: "SCRAM-SHA-256", initialData: state.clientFirstMessage)
                case 11: // SASLContinue
                    guard var state = scram else { throw VectorDBError("收到意外的 SCRAM-SHA-256 续传消息。") }
                    let serverFirst = String(decoding: body.dropFirst(4), as: UTF8.self)
                    let clientFinal = try state.processServerFirst(serverFirst)
                    scram = state
                    try await sendSASLResponse(clientFinal)
                case 12: // SASLFinal
                    guard let state = scram else { throw VectorDBError("收到意外的 SCRAM-SHA-256 终结消息。") }
                    let serverFinal = String(decoding: body.dropFirst(4), as: UTF8.self)
                    try state.verifyServerFinal(serverFinal)
                default:
                    throw VectorDBError("不支持的 PostgreSQL 认证类型（code \(authType)）。")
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
        guard !closed, !querying else { throw VectorDBError("PostgreSQL 连接已关闭或正忙。") }
        guard !sql.utf8.contains(0) else { throw VectorDBError("SQL 包含不支持的空字符。") }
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
                throw VectorDBError("PostgreSQL 响应超过 32 MiB，请缩小返回条数或关闭向量列。")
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
            throw VectorDBError("PostgreSQL 协议消息长度异常（\(length) 字节）。")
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
        let message = fields[0x4D] ?? "PostgreSQL 执行失败。" // 'M'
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

/// RFC 5802 / RFC 7677 SCRAM-SHA-256 client authentication state machine.
struct PGSCRAMState: Sendable {
    let password: String
    let clientNonce: String
    let clientFirstBare: String
    var clientFirstMessage: String { "n,,\(clientFirstBare)" }
    private var expectedServerSignature: Data?

    init(password: String, nonce: String? = nil) {
        self.password = password
        if let nonce {
            self.clientNonce = nonce
        } else {
            var random = [UInt8](repeating: 0, count: 18)
            _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
            self.clientNonce = Data(random).base64EncodedString()
        }
        self.clientFirstBare = "n=,r=\(clientNonce)"
    }

    mutating func processServerFirst(_ serverFirst: String) throws -> String {
        var attrs: [String: String] = [:]
        for part in serverFirst.split(separator: ",") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eq])
            let val = String(part[part.index(after: eq)...])
            attrs[key] = val
        }
        guard let serverNonce = attrs["r"], serverNonce.hasPrefix(clientNonce),
              let saltB64 = attrs["s"], let salt = Data(base64Encoded: saltB64),
              let iterStr = attrs["i"], let iterations = Int(iterStr),
              (1...1_000_000).contains(iterations) else {
            throw VectorDBError("PostgreSQL SCRAM-SHA-256 握手参数无效。")
        }

        let saltedPassword = try Self.pbkdf2SHA256(password: password, salt: salt, iterations: iterations)
        let saltedKey = SymmetricKey(data: saltedPassword)
        let clientKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Client Key".utf8), using: saltedKey))
        let storedKey = Data(SHA256.hash(data: clientKey))
        let serverKey = Data(HMAC<SHA256>.authenticationCode(for: Data("Server Key".utf8), using: saltedKey))

        let clientFinalWithoutProof = "c=biws,r=\(serverNonce)"
        let authMessage = "\(clientFirstBare),\(serverFirst),\(clientFinalWithoutProof)"
        let authBytes = Data(authMessage.utf8)

        let clientSignature = Data(HMAC<SHA256>.authenticationCode(for: authBytes, using: SymmetricKey(data: storedKey)))
        let proof = Data(zip(clientKey, clientSignature).map(^))
        expectedServerSignature = Data(HMAC<SHA256>.authenticationCode(for: authBytes, using: SymmetricKey(data: serverKey)))

        return "\(clientFinalWithoutProof),p=\(proof.base64EncodedString())"
    }

    func verifyServerFinal(_ serverFinal: String) throws {
        guard let expected = expectedServerSignature else {
            throw VectorDBError("SCRAM-SHA-256 服务端签名校验状态异常。")
        }
        let expectedTag = "v=\(expected.base64EncodedString())"
        let parts = serverFinal.split(separator: ",").map(String.init)
        guard parts.contains(expectedTag) else {
            throw VectorDBError("PostgreSQL SCRAM-SHA-256 服务端签名不匹配。")
        }
    }

    private static func pbkdf2SHA256(password: String, salt: Data, iterations: Int) throws -> Data {
        let passBytes = Array(password.utf8)
        let saltBytes = Array(salt)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passBytes.map { CChar(bitPattern: $0) }, passBytes.count,
            saltBytes, saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            UInt32(iterations),
            &derived, derived.count
        )
        guard status == kCCSuccess else {
            throw VectorDBError("SCRAM-SHA-256 密钥派生失败。")
        }
        return Data(derived)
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

// MARK: - pgvector Client Implementation

actor PGVectorClient: VectorDBClient {
    typealias TransportFactory = @Sendable (VectorDBProfile, String) async throws -> any PGWireTransport

    private let profile: VectorDBProfile
    private let password: String
    private let transportFactory: TransportFactory
    private var connections: [String: PGWireConnection] = [:]
    private var closed = false

    init(profile: VectorDBProfile, secret: String, transportFactory: TransportFactory? = nil) {
        self.profile = profile
        self.password = secret
        self.transportFactory = transportFactory ?? { prof, _ in
            let transport = try NWPGWireTransport(host: prof.host, port: prof.port,
                                                  scheme: prof.scheme, trustedCA: prof.trustedCA)
            try await transport.connect()
            return transport
        }
    }

    func close() async {
        closed = true
        let all = Array(connections.values)
        connections = [:]
        for conn in all { await conn.close() }
    }

    func testConnection() async throws {
        let db = profile.database.isEmpty ? profile.engine.defaultDatabase : profile.database
        let conn = try await connection(for: db)
        _ = try await conn.query("SELECT 1")
    }

    func listDatabases() async throws -> [String] {
        let initialDB = profile.database.isEmpty ? profile.engine.defaultDatabase : profile.database
        let conn = try await connection(for: initialDB)
        do {
            let res = try await conn.query("""
                SELECT datname FROM pg_database
                WHERE datistemplate = false AND datallowconn = true
                ORDER BY (datname = current_database()) DESC, datname ASC
                """)
            let names = res.rows.compactMap { $0.first ?? nil }
            return names.isEmpty ? [initialDB] : names
        } catch {
            return [initialDB]
        }
    }

    func listCollections(in database: String) async throws -> [String] {
        let conn = try await connection(for: database)
        let res = try await conn.query("""
            SELECT CASE WHEN n.nspname = 'public' AND strpos(c.relname, '.') = 0 THEN c.relname ELSE n.nspname || '.' || c.relname END AS table_name
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p')
              AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND strpos(n.nspname, '.') = 0
              AND EXISTS (
                SELECT 1 FROM pg_attribute a
                JOIN pg_type t ON t.oid = a.atttypid
                WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                  AND t.typname IN ('vector', 'halfvec', 'sparsevec')
              )
            ORDER BY 1
            """)
        return res.rows.compactMap { $0.first ?? nil }
    }

    func describeCollection(_ name: String, in database: String) async throws -> VectorCollectionDetail {
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(name)
        let sLit = Self.sqlLiteral(schema)
        let tLit = Self.sqlLiteral(table)

        let colRes = try await conn.query("""
            SELECT a.attname,
                   format_type(a.atttypid, a.atttypmod) AS full_type,
                   t.typname AS base_type,
                   CASE WHEN pk.is_pk THEN 't' ELSE 'f' END AS is_pk,
                   CASE WHEN (a.attidentity <> '' OR COALESCE(pg_get_expr(ad.adbin, ad.adrelid), '') LIKE 'nextval(%') THEN 't' ELSE 'f' END AS is_auto,
                   COALESCE(col_description(c.oid, a.attnum), '') AS comment
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_attribute a ON a.attrelid = c.oid
            JOIN pg_type t ON t.oid = a.atttypid
            LEFT JOIN pg_attrdef ad ON ad.adrelid = c.oid AND ad.adnum = a.attnum
            LEFT JOIN (
              SELECT i.indrelid, key.attnum, true AS is_pk
              FROM pg_index i CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS key(attnum, pos)
              WHERE i.indisprimary AND key.pos <= i.indnkeyatts
            ) pk ON pk.indrelid = c.oid AND pk.attnum = a.attnum
            WHERE n.nspname = \(sLit) AND c.relname = \(tLit)
              AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """)

        var fields: [VectorFieldSchema] = []
        for row in colRes.rows {
            guard row.count >= 6, let colName = row[0] else { continue }
            let fullType = row[1] ?? "text"
            let baseType = (row[2] ?? "").lowercased()
            let isPK = row[3] == "t" || row[3] == "true"
            let isAuto = row[4] == "t" || row[4] == "true"
            let comment = row[5] ?? ""
            let isVec = ["vector", "halfvec", "sparsevec"].contains(baseType)
            let dim = isVec ? Self.extractVectorDimension(fullType) : nil
            fields.append(VectorFieldSchema(
                name: colName,
                dataType: fullType,
                isPrimary: isPK,
                autoID: isAuto,
                isVector: isVec,
                dimension: dim,
                maxLength: nil,
                description: comment
            ))
        }

        let idxRes = try? await conn.query("""
            SELECT i.relname AS index_name,
                   am.amname AS index_type,
                   COALESCE(a.attname, '') AS column_name,
                   pg_get_indexdef(ix.indexrelid) AS index_def
            FROM pg_class t
            JOIN pg_namespace n ON n.oid = t.relnamespace
            JOIN pg_index ix ON ix.indrelid = t.oid
            JOIN pg_class i ON i.oid = ix.indexrelid
            JOIN pg_am am ON am.oid = i.relam
            LEFT JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = ix.indkey[0]
            WHERE n.nspname = \(sLit) AND t.relname = \(tLit)
            ORDER BY i.relname
            """)

        var indexes: [VectorIndexInfo] = []
        for row in idxRes?.rows ?? [] {
            guard row.count >= 4, let idxName = row[0] else { continue }
            let idxType = (row[1] ?? "").uppercased()
            let colName = row[2] ?? ""
            let idxDef = row[3] ?? ""
            let metric = Self.detectMetric(fromIndexDef: idxDef)
            indexes.append(VectorIndexInfo(
                indexName: idxName,
                fieldName: colName,
                indexType: idxType,
                metricType: metric,
                params: idxDef.isEmpty ? [:] : ["definition": idxDef]
            ))
        }

        let qualified = Self.quoteQualified(schema: schema, table: table)
        let countRes = try? await conn.query("""
            SELECT CASE
              WHEN c.reltuples > 100000 THEN c.reltuples::bigint
              ELSE (SELECT count(*) FROM \(qualified))
            END
            FROM pg_class c
            JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = \(sLit) AND c.relname = \(tLit)
            """)
        let parsedCount = (countRes?.rows.first?.first ?? nil).flatMap(Int64.init)

        let extRes = try? await conn.query("SELECT extversion FROM pg_extension WHERE extname = 'vector'")
        let extVersion = extRes?.rows.first?.first ?? nil
        let desc = extVersion.map { "pgvector \($0) · \(schema).\(table)" } ?? "\(schema).\(table)"

        let metaSummary: VectorJSONValue = .object([
            "database": .string(database),
            "schema": .string(schema),
            "table": .string(table),
            "pgvectorVersion": extVersion.map(VectorJSONValue.string) ?? .null,
            "rowCount": parsedCount.map(VectorJSONValue.int) ?? .null,
            "columns": .array(fields.map { f in
                .object([
                    "name": .string(f.name),
                    "type": .string(f.dataType),
                    "primaryKey": .bool(f.isPrimary),
                    "autoID": .bool(f.autoID),
                    "dimension": f.dimension.map { .int(Int64($0)) } ?? .null,
                ])
            }),
            "indexes": .array(indexes.map { idx in
                .object([
                    "name": .string(idx.indexName),
                    "field": .string(idx.fieldName),
                    "type": .string(idx.indexType),
                    "metric": .string(idx.metricType),
                    "definition": .string(idx.params["definition"] ?? ""),
                ])
            }),
        ])

        return VectorCollectionDetail(
            database: database,
            name: name,
            description: desc,
            loadState: "READY",
            rowCount: parsedCount,
            shardsNum: nil,
            enableDynamicField: false,
            fields: fields,
            indexes: indexes,
            partitions: [],
            rawJSON: metaSummary.prettyJSON()
        )
    }

    func loadCollection(_ name: String, in database: String) async throws {}
    func releaseCollection(_ name: String, in database: String) async throws {}

    func createCollection(_ request: VectorCreateCollectionRequest) async throws {
        let name = request.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VectorDBError("请输入向量表名称。") }
        guard (1...16_000).contains(request.dimension) else {
            throw VectorDBError("pgvector 向量维度必须在 1 到 16000 之间。")
        }
        let pkName = request.primaryFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let vecName = request.vectorFieldName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkName.isEmpty, !vecName.isEmpty else {
            throw VectorDBError("请填写主键字段名和向量字段名。")
        }

        let conn = try await connection(for: request.database)
        _ = try await conn.query("CREATE EXTENSION IF NOT EXISTS vector")

        let (schema, table) = Self.splitQualifiedName(name)
        let qualified = Self.quoteQualified(schema: schema, table: table)
        let pkType: String
        if request.idType == "VarChar" {
            pkType = "TEXT PRIMARY KEY"
        } else if request.autoID {
            pkType = "BIGSERIAL PRIMARY KEY"
        } else {
            pkType = "BIGINT PRIMARY KEY"
        }

        let createSQL = """
            CREATE TABLE \(qualified) (
              \(Self.quoteIdent(pkName)) \(pkType),
              content TEXT,
              metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
              \(Self.quoteIdent(vecName)) vector(\(request.dimension))
            )
            """
        _ = try await conn.query(createSQL)

        let opsClass = Self.opsClass(for: request.metricType)
        let indexSQL = "CREATE INDEX ON \(qualified) USING hnsw (\(Self.quoteIdent(vecName)) \(opsClass))"
        _ = try? await conn.query(indexSQL)
    }

    func dropCollection(_ name: String, in database: String) async throws {
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(name)
        _ = try await conn.query("DROP TABLE \(Self.quoteQualified(schema: schema, table: table))")
    }

    func queryEntities(collection: String, in database: String, request: VectorBrowseRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)

        let selectedCols = Self.selectList(detail: detail, includeVectors: request.includeVectors)
        var sql = "SELECT \(selectedCols) FROM \(qualified)"
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty {
            sql += " WHERE (\(filter)\n)"
        }
        if let pk = detail?.primaryKeyField?.name {
            sql += " ORDER BY \(Self.quoteIdent(pk)) ASC"
        }
        sql += " LIMIT \(limit) OFFSET \(offset)"

        let start = ContinuousClock.now
        let res = try await conn.queryReadOnly(sql)
        let latencyMs = Self.elapsedMs(since: start)
        return Self.buildResult(pgResult: res, detail: detail, includeDistance: false,
                                requestedLimit: limit, latencyMs: latencyMs, sql: sql)
    }

    func searchVectors(in database: String, request: VectorSearchRequest,
                       detail: VectorCollectionDetail?) async throws -> VectorQueryResult {
        let collection = request.collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collection.isEmpty else { throw VectorDBError("请选择要检索的向量表。") }
        let targetField = request.vectorField.isEmpty
            ? (detail?.vectorFields.first?.name ?? "")
            : request.vectorField
        guard !targetField.isEmpty else { throw VectorDBError("请选择目标向量列。") }

        let expectedDim = detail?.fields.first(where: { $0.name == targetField })?.dimension
        let vector = try VectorInputParser.parse(request.vectorText, expectedDimension: expectedDim)
        let limit = max(1, min(request.limit, 500))
        let offset = max(0, request.offset)

        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)

        let metric = detail?.metricType(for: targetField) ?? "COSINE"
        let op = Self.distanceOperator(for: metric)
        let vecCol = Self.quoteIdent(targetField)
        let vecLiteral = "'[" + vector.map { String($0) }.joined(separator: ",") + "]'::vector"

        var colExprs: [String] = []
        if let pk = detail?.primaryKeyField?.name {
            colExprs.append(Self.quoteIdent(pk))
        }
        colExprs.append("(\(vecCol) \(op) \(vecLiteral)) AS distance")
        if let detail {
            let pkName = detail.primaryKeyField?.name
            for field in detail.fields where field.name != pkName {
                if field.isVector && !request.includeVectors { continue }
                colExprs.append(field.isVector ? "\(Self.quoteIdent(field.name))::text AS \(Self.quoteIdent(field.name))" : Self.quoteIdent(field.name))
            }
        }

        var sql = "SELECT \(colExprs.joined(separator: ", ")) FROM \(qualified)"
        let filter = request.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty {
            sql += " WHERE (\(filter)\n)"
        }
        sql += " ORDER BY \(vecCol) \(op) \(vecLiteral) LIMIT \(limit) OFFSET \(offset)"

        let start = ContinuousClock.now
        let res = try await conn.queryReadOnly(sql)
        let latencyMs = Self.elapsedMs(since: start)
        return Self.buildResult(pgResult: res, detail: detail, includeDistance: true,
                                requestedLimit: limit, latencyMs: latencyMs, sql: sql)
    }

    func insertEntities(collection: String, in database: String,
                        rows: [[String: VectorJSONValue]], detail: VectorCollectionDetail?) async throws -> Int {
        guard !rows.isEmpty else { throw VectorDBError("没有可插入的记录。") }
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)

        var colOrder: [String] = []
        var seen: Set<String> = []
        for row in rows {
            for key in row.keys.sorted() where seen.insert(key).inserted {
                colOrder.append(key)
            }
        }
        guard !colOrder.isEmpty else { throw VectorDBError("插入记录没有有效字段。") }

        let vectorCols = Set(detail?.vectorFields.map(\.name) ?? [])
        let fieldTypes = Dictionary(uniqueKeysWithValues: (detail?.fields ?? []).map { ($0.name, $0.dataType.lowercased()) })

        var tuples: [String] = []
        for row in rows {
            let vals = colOrder.map { col -> String in
                let val = row[col] ?? .null
                return Self.sqlValue(val, isVector: vectorCols.contains(col), columnType: fieldTypes[col])
            }
            tuples.append("(\(vals.joined(separator: ", ")))")
        }

        let colList = colOrder.map(Self.quoteIdent).joined(separator: ", ")
        let sql = "INSERT INTO \(qualified) (\(colList)) VALUES \(tuples.joined(separator: ", "))"
        let res = try await conn.query(sql)
        return res.affectedRows > 0 ? res.affectedRows : rows.count
    }

    func deleteEntities(collection: String, in database: String,
                        primaryKeys: [VectorPrimaryKey], detail: VectorCollectionDetail?) async throws -> Int {
        guard let detail, let pkName = detail.primaryKeyField?.name else {
            throw VectorDBError("删除需要单列主键；不支持复合主键。")
        }
        guard !primaryKeys.isEmpty else { throw VectorDBError("没有可删除的主键值。") }
        let conn = try await connection(for: database)
        let (schema, table) = Self.splitQualifiedName(collection)
        let qualified = Self.quoteQualified(schema: schema, table: table)
        let literals = primaryKeys.map { key -> String in
            switch key {
            case let .int64(v): return String(v)
            case let .uint64(v): return String(v)
            case let .string(v): return Self.sqlLiteral(v)
            }
        }.joined(separator: ", ")
        // Recheck the primary key on the server in case cached metadata has changed.
        let relation = Self.sqlLiteral(qualified)
        let keyName = Self.sqlLiteral(pkName)
        let sql = """
            DELETE FROM \(qualified) WHERE \(Self.quoteIdent(pkName)) IN (\(literals))
              AND EXISTS (SELECT 1 FROM pg_index i JOIN pg_attribute a
                            ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
                          WHERE i.indrelid = \(relation)::regclass AND i.indisprimary
                            AND i.indnkeyatts = 1 AND a.attname = \(keyName))
            """
        let res = try await conn.query(sql)
        return res.affectedRows
    }

    // MARK: - Connection Pool & SQL Helpers

    private func connection(for database: String) async throws -> PGWireConnection {
        guard !closed else { throw CancellationError() }
        let db = database.isEmpty ? profile.engine.defaultDatabase : database
        if let existing = connections[db] {
            return existing
        }
        let user = profile.username.isEmpty ? "postgres" : profile.username
        let transport = try await transportFactory(profile, db)
        let conn = PGWireConnection(transport: transport)
        do {
            try await conn.startup(user: user, database: db, password: password)
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            connections[db] = conn
            return conn
        } catch {
            await conn.close()
            throw error
        }
    }

    static func splitQualifiedName(_ raw: String) -> (schema: String, table: String) {
        if let dot = raw.firstIndex(of: ".") {
            let s = String(raw[..<dot])
            let t = String(raw[raw.index(after: dot)...])
            if !s.isEmpty && !t.isEmpty { return (s, t) }
        }
        return ("public", raw)
    }

    static func quoteIdent(_ ident: String) -> String {
        "\"\(ident.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    static func quoteQualified(schema: String, table: String) -> String {
        "\(quoteIdent(schema)).\(quoteIdent(table))"
    }

    static func sqlLiteral(_ text: String) -> String {
        "E'\(text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''"))'"
    }

    static func extractVectorDimension(_ fullType: String) -> Int? {
        guard let open = fullType.firstIndex(of: "("),
              let close = fullType.firstIndex(of: ")"), open < close else { return nil }
        return Int(fullType[fullType.index(after: open)..<close].trimmingCharacters(in: .whitespaces))
    }

    static func detectMetric(fromIndexDef def: String) -> String {
        let lower = def.lowercased()
        if lower.contains("_cosine_ops") { return "COSINE" }
        if lower.contains("_l2_ops") { return "L2" }
        if lower.contains("_ip_ops") { return "IP" }
        if lower.contains("_l1_ops") { return "L1" }
        if lower.contains("_hamming_ops") { return "HAMMING" }
        if lower.contains("_jaccard_ops") { return "JACCARD" }
        return ""
    }

    static func distanceOperator(for metric: String) -> String {
        switch metric.uppercased() {
        case "L2": return "<->"
        case "IP": return "<#>"
        case "L1": return "<+>"
        case "HAMMING": return "<~>"
        case "JACCARD": return "<%>"
        default: return "<=>" // COSINE
        }
    }

    private static func opsClass(for metric: String) -> String {
        switch metric.uppercased() {
        case "L2": return "vector_l2_ops"
        case "IP": return "vector_ip_ops"
        case "L1": return "vector_l1_ops"
        default: return "vector_cosine_ops"
        }
    }

    private static func selectList(detail: VectorCollectionDetail?, includeVectors: Bool) -> String {
        guard let detail, !detail.fields.isEmpty else { return "*" }
        let cols = detail.fields.compactMap { field -> String? in
            if field.isVector {
                return includeVectors ? "\(quoteIdent(field.name))::text AS \(quoteIdent(field.name))" : nil
            }
            return quoteIdent(field.name)
        }
        return cols.isEmpty ? "*" : cols.joined(separator: ", ")
    }

    private static func sqlValue(_ value: VectorJSONValue, isVector: Bool, columnType: String?) -> String {
        switch value {
        case .null:
            return "NULL"
        case let .bool(b):
            return b ? "TRUE" : "FALSE"
        case let .int(v):
            return String(v)
        case let .uint(v):
            return String(v)
        case let .double(v):
            return v.isFinite ? String(v) : "NULL"
        case let .string(s):
            if isVector { return "\(sqlLiteral(s))::vector" }
            if columnType?.contains("jsonb") == true { return "\(sqlLiteral(s))::jsonb" }
            return sqlLiteral(s)
        case let .array(items):
            if isVector {
                let nums = items.compactMap(\.doubleValue).map { String($0) }.joined(separator: ",")
                return "'[\(nums)]'::vector"
            }
            let jsonText = value.compactJSON()
            return columnType?.contains("json") == true ? "\(sqlLiteral(jsonText))::jsonb" : sqlLiteral(jsonText)
        case .object:
            let jsonText = value.compactJSON()
            return columnType?.contains("json") == true ? "\(sqlLiteral(jsonText))::jsonb" : sqlLiteral(jsonText)
        }
    }

    private static func buildResult(pgResult: PGQueryResult, detail: VectorCollectionDetail?,
                                    includeDistance: Bool, requestedLimit: Int,
                                    latencyMs: Int, sql: String) -> VectorQueryResult {
        let columns = pgResult.columns.map(\.name)
        let pkName = detail?.primaryKeyField?.name
        let vectorCols = Set(detail?.vectorFields.map(\.name) ?? [])

        var entityRows: [VectorEntityRow] = []
        entityRows.reserveCapacity(pgResult.rows.count)
        var gridRows: [[JDBCCell]] = []
        gridRows.reserveCapacity(pgResult.rows.count)

        for (rowIdx, rawRow) in pgResult.rows.enumerated() {
            var fieldDict: [String: VectorJSONValue] = [:]
            var cells: [JDBCCell] = []
            var pkValue: VectorPrimaryKey?
            var distance: Double?

            for (colIdx, colName) in columns.enumerated() {
                let rawVal = rawRow.indices.contains(colIdx) ? rawRow[colIdx] : nil
                guard let rawVal else {
                    fieldDict[colName] = .null
                    cells.append(JDBCCell(kind: .null, value: ""))
                    continue
                }

                if includeDistance, colIdx == (pkName == nil ? 0 : 1), let d = Double(rawVal), d.isFinite {
                    distance = d
                    fieldDict[colName] = .double(d)
                    cells.append(JDBCCell(kind: .number, value: String(format: "%.6f", d)))
                    continue
                }

                if colName == pkName {
                    let integerOIDs: Set<UInt32> = [20, 21, 23]
                    if integerOIDs.contains(pgResult.columns[colIdx].typeOID) {
                        pkValue = Int64(rawVal).map(VectorPrimaryKey.int64)
                    } else {
                        pkValue = .string(rawVal)
                    }
                }

                if vectorCols.contains(colName), let parsedVec = try? VectorInputParser.parse(rawVal) {
                    let val = VectorJSONValue.array(parsedVec.map(VectorJSONValue.double))
                    fieldDict[colName] = val
                    cells.append(val.toGridCell())
                } else if rawVal.hasPrefix("{") || rawVal.hasPrefix("["),
                          let data = rawVal.data(using: .utf8),
                          let jsonObj = try? JSONSerialization.jsonObject(with: data) {
                    let val = VectorJSONValue(foundation: jsonObj)
                    fieldDict[colName] = val
                    cells.append(val.toGridCell())
                } else if let intVal = Int64(rawVal) {
                    fieldDict[colName] = .int(intVal)
                    cells.append(JDBCCell(kind: .number, value: rawVal))
                } else if let dblVal = Double(rawVal), rawVal.contains(".") {
                    fieldDict[colName] = .double(dblVal)
                    cells.append(JDBCCell(kind: .number, value: rawVal))
                } else {
                    fieldDict[colName] = .string(rawVal)
                    cells.append(JDBCCell(kind: .text, value: rawVal))
                }
            }

            let rowJSON = VectorJSONValue.object(fieldDict).prettyJSON()
            entityRows.append(VectorEntityRow(
                id: pkValue.map { "\($0.display)#\(rowIdx)" } ?? "row-\(rowIdx)",
                primaryKeyValue: pkValue,
                distance: distance,
                fields: fieldDict,
                rawJSON: rowJSON
            ))
            gridRows.append(cells)
        }

        let gridResult = JDBCResult(
            columns: columns,
            rows: gridRows,
            truncated: entityRows.count >= requestedLimit,
            updates: -1
        )
        return VectorQueryResult(
            columns: columns,
            rows: entityRows,
            gridResult: gridResult,
            hasMore: entityRows.count >= requestedLimit,
            nextCursor: nil,
            latencyMs: latencyMs,
            requestPreview: sql
        )
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let ms = Double(duration.components.seconds) * 1000.0
            + Double(duration.components.attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}
