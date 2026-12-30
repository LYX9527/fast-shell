import AppKit
import CommonCrypto
import Network
import Observation
import os
import Security

enum RFBFailure: Error, Equatable {
    case endpoint, transport, timeout, version, credentialsRequired, unsupportedSecurity
    case unsupportedTLS, tlsHandshake, authentication, protocolViolation, limit, image

    static func network(_ error: NWError) -> Self {
        switch error {
        case .posix(.EPROTONOSUPPORT): .unsupportedTLS
        case .posix(.EPROTO): .protocolViolation
        case .posix(.EPROTOTYPE): .version
        case .posix(.EACCES): .credentialsRequired
        case .tls: .tlsHandshake
        default: .transport
        }
    }

    var caption: LocalizedStringResource {
        switch self {
        case .endpoint: "VNC 主机或端口无效。"
        case .transport: "VNC 网络连接失败或已关闭。"
        case .timeout: "VNC 服务器响应超时。"
        case .version: "VNC 服务器未提供受支持的 RFB 3.7 或 3.8 协议。"
        case .credentialsRequired: "VNC 服务器需要密码。请先在连接设置中配置密码。"
        case .unsupportedSecurity: "VNC 服务器未提供与当前密码设置匹配的安全类型。"
        case .unsupportedTLS: "VNC 服务器未提供与当前密码设置匹配的 VeNCrypt 证书认证。不会回退到未加密连接。"
        case .tlsHandshake: "VNC TLS 握手或证书验证失败。请检查证书是否受信任并与连接的主机名或 IP 匹配。"
        case .authentication: "VNC 身份验证失败。"
        case .protocolViolation: "VNC 服务器发送了无效或不受支持的消息。"
        case .limit: "VNC 服务器发送的数据超出客户端限制。"
        case .image: "无法显示 VNC 远程画面。"
        }
    }
}

@MainActor
@Observable
final class VNCSession {
    enum Phase {
        case idle, connecting, connected, failed(RFBFailure)
        var isFailure: Bool { if case .failed = self { true } else { false } }
    }

    private let host: String
    private let port: UInt16
    private let tlsServerName: String?
    private let password: String?
    let requiresTLS: Bool
    @ObservationIgnored nonisolated(unsafe) private var tunnelRelease: (@Sendable () -> Void)?
    var endpoint: String {
        let displayHost = tlsServerName ?? host
        return displayHost.contains(":") ? "[\(displayHost)]:\(port)" : "\(displayHost):\(port)"
    }
    private(set) var phase: Phase = .idle
    private(set) var frame: CGImage?
    private(set) var input: VNCInput?
    var clipboardSyncEnabled: Bool = false
    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var worker: Task<Void, Never>?

    /// The workspace owns this reference. Hiding the workbench releases input but
    /// does not end the session. Pass nil only for explicitly passwordless profiles.
    init(host: String, port: UInt16, password: String?, requiresTLS: Bool,
         tlsServerName: String? = nil, tunnelRelease: (@Sendable () -> Void)? = nil) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        self.port = port
        self.password = password
        self.requiresTLS = requiresTLS
        self.tlsServerName = tlsServerName
        self.tunnelRelease = tunnelRelease
    }

    deinit {
        worker?.cancel()
        connection?.cancel()
        tunnelRelease?()
    }

    func connect() {
        guard connection == nil else { return }
        let password = password
        guard !host.isEmpty, port != 0, let port = NWEndpoint.Port(rawValue: port) else {
            phase = .failed(.endpoint)
            return
        }
        let requiresTLS = requiresTLS
        let connection = RFBTransport.connection(host: host, port: port, requiresTLS: requiresTLS,
                                                 hasPassword: password != nil, tlsServerName: tlsServerName)
        self.connection = connection
        let client = RFBClient(connection: connection, requiresTLS: requiresTLS)
        phase = .connecting
        worker = Task { [weak self] in
            do {
                try await client.run(password: password) { [weak self] event in
                    guard let self, self.connection === connection else { return }
                    switch event {
                    case .ready:
                        self.input = VNCInput(connection: connection)
                        self.phase = .connected
                    case .frame(let image):
                        self.input?.resize(width: image.width, height: image.height)
                        self.frame = image
                    case .serverCutText(let text):
                        if self.clipboardSyncEnabled, !text.isEmpty {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                    }
                }
            } catch {
                guard let self, self.connection === connection else { return }
                self.disconnect()
                self.phase = .failed(error as? RFBFailure ?? .transport)
            }
        }
    }

    func sendLocalClipboard() {
        guard clipboardSyncEnabled, case .connected = phase,
              let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        input?.sendCutText(text)
    }

    func disconnect() {
        let oldConnection = connection
        connection = nil // Ignore frames and errors from a replaced connection.
        if let input {
            input.finish(worker: worker)
        } else {
            worker?.cancel()
            oldConnection?.cancel()
        }
        worker = nil
        input = nil
        frame = nil
        let release = tunnelRelease
        tunnelRelease = nil
        release?()
        phase = .idle
    }
}

// MARK: - RFB transport

private enum RFBTransport {
    static func connection(host: String, port: NWEndpoint.Port, requiresTLS: Bool, hasPassword: Bool,
                           tlsServerName: String? = nil) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        if requiresTLS {
            let verifyBase = (tlsServerName?.isEmpty == false ? tlsServerName! : host)
            let expectedHost = verifyBase.hasSuffix(".") ? String(verifyBase.dropLast()) : verifyBase
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
            sec_protocol_options_set_peer_authentication_required(options, true)
            if IPv4Address(expectedHost) == nil && IPv6Address(expectedHost) == nil {
                sec_protocol_options_set_tls_server_name(options, expectedHost)
            }
            sec_protocol_options_set_verify_block(options, { _, peer, complete in
                let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, expectedHost as CFString)
                guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { complete(false); return }
                complete(SecTrustEvaluateWithError(trust, nil))
            }, DispatchQueue(label: "com.fastshell.vnc.trust"))

            // TLS sits above a framer that only becomes ready after VeNCrypt
            // accepts the X509 subtype. The application cannot write credentials
            // to the same socket until Network.framework has established TLS.
            let upgrade = NWProtocolFramer.Options(definition: VeNCryptFramer.definition)
            upgrade[VeNCryptFramer.passwordOption] = hasPassword
            parameters.defaultProtocolStack.applicationProtocols.insert(upgrade, at: 0)
            parameters.defaultProtocolStack.applicationProtocols.insert(tls, at: 0)
        }
        return NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    }
}

private final class VeNCryptFramer: NWProtocolFramerImplementation {
    static let label = "FastShellVeNCrypt"
    static let definition = NWProtocolFramer.Definition(implementation: VeNCryptFramer.self)
    static let passwordOption = "hasPassword"
    private static let securityType: UInt8 = 19
    private static let version: [UInt8] = [0, 2]
    private static let x509None: UInt32 = 260
    private static let x509VNC: UInt32 = 261

    private enum Stage {
        case banner, securityCount, securityTypes(Int), version, versionResult, subtypeCount, subtypes(Int), subtypeResult
        case upgraded

        var length: Int {
            switch self {
            case .banner: 12
            case .securityCount, .versionResult, .subtypeCount, .subtypeResult: 1
            case .securityTypes(let count): count
            case .version: 2
            case .subtypes(let count): count * 4
            case .upgraded: 0
            }
        }
    }

    private let hasPassword: Bool
    private var stage = Stage.banner

    required init(framer: NWProtocolFramer.Instance) {
        // Missing settings must not select a passwordless subtype.
        hasPassword = framer.options[Self.passwordOption] as? Bool ?? true
    }

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while stage.length > 0 {
            let length = stage.length
            var bytes = [UInt8]()
            var ended = false
            _ = framer.parseInput(minimumIncompleteLength: length, maximumLength: length) { buffer, complete in
                ended = complete
                guard let buffer, buffer.count == length else { return 0 }
                bytes = Array(buffer)
                return length
            }
            guard !bytes.isEmpty else {
                if ended { return fail(framer, .ECONNRESET) }
                return length
            }
            switch stage {
            case .banner:
                guard RFBVersion.isSupported(bytes) else { return fail(framer, .EPROTOTYPE) }
                framer.writeOutput(data: Data(bytes))
                stage = .securityCount
            case .securityCount:
                guard bytes[0] != 0 else { return fail(framer, .EPROTONOSUPPORT) }
                stage = .securityTypes(Int(bytes[0]))
            case .securityTypes:
                guard bytes.contains(Self.securityType) else { return fail(framer, .EPROTONOSUPPORT) }
                framer.writeOutput(data: Data([Self.securityType]))
                stage = .version
            case .version:
                guard bytes == Self.version else { return fail(framer, .EPROTONOSUPPORT) }
                framer.writeOutput(data: Data(Self.version))
                stage = .versionResult
            case .versionResult:
                guard bytes[0] == 0 else { return fail(framer, .EPROTONOSUPPORT) }
                stage = .subtypeCount
            case .subtypeCount:
                guard bytes[0] != 0 else { return fail(framer, .EPROTONOSUPPORT) }
                stage = .subtypes(Int(bytes[0]))
            case .subtypes:
                let offered = stride(from: 0, to: bytes.count, by: 4).map { bytes.rfb32($0) }
                let required = hasPassword ? Self.x509VNC : Self.x509None
                guard offered.contains(required) else {
                    return fail(framer, !hasPassword && offered.contains(Self.x509VNC) ? .EACCES : .EPROTONOSUPPORT)
                }
                var choice = Data()
                choice.rfbAppend(required)
                framer.writeOutput(data: choice)
                stage = .subtypeResult
            case .subtypeResult:
                guard bytes[0] == 1 else { return fail(framer, .EPROTONOSUPPORT) }
                stage = .upgraded
                framer.passThroughInput()
                framer.passThroughOutput()
                framer.markReady()
            case .upgraded:
                break
            }
        }
        return 0
    }

    private func fail(_ framer: NWProtocolFramer.Instance, _ error: POSIXErrorCode) -> Int {
        framer.markFailed(error: .posix(error))
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message,
                      messageLength: Int, isComplete: Bool) {
        // Normal traffic bypasses this callback once the upgrade is ready.
        framer.markFailed(error: .posix(.EPROTO))
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

// MARK: - RFB protocol and framebuffer

private enum RFBVersion {
    static let rfb37 = "RFB 003.007\n".utf8
    static let rfb38 = "RFB 003.008\n".utf8

    static func isSupported(_ bytes: [UInt8]) -> Bool { bytes.elementsEqual(rfb38) || bytes.elementsEqual(rfb37) }
}

private enum RFBLimit {
    static let side = 8_192
    static let pixels = 16 * 1_024 * 1_024
    static let updateBytes = 2 * pixels * 4
    static let rectangles = 4_096
    static let desktopName = 64 * 1_024
    static let cutText = 1 * 1_024 * 1_024
    static let chunk = 256 * 1_024
}

private extension Array where Element == UInt8 {
    func rfb16(_ index: Int) -> Int {
        Int(self[index]) << 8 | Int(self[index + 1])
    }

    func rfb32(_ index: Int) -> UInt32 {
        UInt32(self[index]) << 24 | UInt32(self[index + 1]) << 16 |
        UInt32(self[index + 2]) << 8 | UInt32(self[index + 3])
    }
}

extension Data {
    mutating func rfbAppend<T: FixedWidthInteger>(_ value: T) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }
}

private actor RFBClient {
    enum Event: Sendable { case ready, frame(CGImage), serverCutText(String) }

    private let connection: NWConnection
    private let requiresTLS: Bool
    private let zrle = VNCZRLEDecoder()
    private var buffer = Data()
    private var offset = 0
    private var endOfStream = false
    private var deadline: Task<Void, Never>?
    private var deadlineGeneration: UInt64 = 0
    private var timedOut = false

    init(connection: NWConnection, requiresTLS: Bool) {
        self.connection = connection
        self.requiresTLS = requiresTLS
    }

    func run(password: String?, event: @MainActor @Sendable (Event) -> Void) async throws {
        let connection = connection
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            defer { connection.cancel() }
            do {
                armDeadline(.seconds(15))
                try await start()
                var display = try await handshake(password: password)
                try await configure()
                try await request(display, incremental: false)
                clearDeadline()
                await event(.ready)

                let clock = ContinuousClock()
                var fullRefreshDeadline: ContinuousClock.Instant? = clock.now.advanced(by: .seconds(30))
                while true {
                    // Wait indefinitely only for the beginning of an incremental
                    // update. A full refresh must make progress, even if the server
                    // sends unrelated or empty messages between frames.
                    if let fullRefreshDeadline { armDeadline(clock.now.duration(to: fullRefreshDeadline)) }
                    let type = try await header(1)[0]
                    if fullRefreshDeadline == nil { armDeadline(.seconds(30)) }
                    switch type {
                    case 0:
                        let nextRequest = clock.now.advanced(by: .milliseconds(33))
                        let result = try await update(&display)
                        if result.changed {
                            await event(.frame(try display.image()))
                            fullRefreshDeadline = result.resized ? clock.now.advanced(by: .seconds(30)) : nil
                        }
                        try await clock.sleep(until: nextRequest)
                        try await request(display, incremental: fullRefreshDeadline == nil)
                    case 2: // Bell (not surfaced).
                        break
                    case 3: // ServerCutText: bounded read; bridged only when user opts in on VNCSession.
                        let cut = try await header(7)
                        let length = Int(cut.rfb32(3))
                        guard length <= RFBLimit.cutText else { throw RFBFailure.limit }
                        let textBytes = try await read(length)
                        let decoded = String(data: textBytes, encoding: .utf8)
                            ?? String(data: textBytes, encoding: .isoLatin1)
                            ?? ""
                        if !decoded.isEmpty {
                            await event(.serverCutText(decoded))
                        }
                    default:
                        // A color-map message is not valid with the requested true-color format.
                        throw RFBFailure.protocolViolation
                    }
                    clearDeadline()
                }
            } catch {
                clearDeadline()
                if timedOut { throw RFBFailure.timeout }
                throw error
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private func start() async throws {
        let connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let pending = OSAllocatedUnfairLock(initialState: Optional(continuation))
            connection.stateUpdateHandler = { state in
                let result: Result<Void, Error>
                switch state {
                case .ready: result = .success(())
                case .failed(let error): result = .failure(RFBFailure.network(error))
                case .waiting(let error):
                    // Network.framework can report a TLS/VeNCrypt failure as
                    // waiting for another address rather than failing the socket.
                    let failure = RFBFailure.network(error)
                    guard failure != .transport else { return }
                    result = .failure(failure)
                case .cancelled: result = .failure(CancellationError())
                default: return
                }
                let continuation = pending.withLock { value in
                    defer { value = nil }
                    return value
                }
                connection.stateUpdateHandler = nil
                continuation?.resume(with: result)
            }
            connection.start(queue: DispatchQueue(label: "com.fastshell.vnc.transport"))
        }
    }

    private func handshake(password: String?) async throws -> RFBFramebuffer {
        let expectsResult: Bool
        if requiresTLS {
            // VeNCrypt's RFB negotiation ran below TLS on this connection. Its
            // X509 subtypes always use SecurityResult, including X509None on 3.7.
            expectsResult = true
        } else {
            expectsResult = try await negotiateLegacySecurity(hasPassword: password != nil)
        }
        if let password {
            let challenge = try await read(16)
            try await send(Self.vncResponse(password: password, challenge: challenge))
        }
        if expectsResult {
            guard try await header(4).rfb32(0) == 0 else { throw RFBFailure.authentication }
        }
        try await send(Data([1])) // ClientInit: request a shared desktop.
        let info = try await header(24)
        let display = try RFBFramebuffer(width: info.rfb16(0), height: info.rfb16(2))
        let nameLength = Int(info.rfb32(20))
        guard nameLength <= RFBLimit.desktopName else { throw RFBFailure.limit }
        try await discard(nameLength)
        return display
    }

    private func negotiateLegacySecurity(hasPassword: Bool) async throws -> Bool {
        let banner = try await header(12)
        guard RFBVersion.isSupported(banner) else { throw RFBFailure.version }
        try await send(Data(banner))
        let count = Int(try await header(1)[0])
        guard count > 0 else { throw RFBFailure.unsupportedSecurity }
        let offered = try await read(count)
        // A configured password never falls back to unauthenticated VNC.
        let required: UInt8 = hasPassword ? 2 : 1
        guard offered.contains(required) else {
            throw !hasPassword && offered.contains(2) ? RFBFailure.credentialsRequired : RFBFailure.unsupportedSecurity
        }
        try await send(Data([required]))
        // RFB 3.7 omits SecurityResult for legacy None.
        return hasPassword || banner.elementsEqual(RFBVersion.rfb38)
    }

    private static func vncResponse(password: String, challenge: Data) throws -> Data {
        // RFB legacy VNC Auth uses the first eight password bytes, bit-reversed
        // per DES byte, and encrypts both challenge blocks in ECB without padding.
        var key = [UInt8](repeating: 0, count: 8)
        defer { key.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) } } }
        for (index, byte) in password.utf8.prefix(8).enumerated() {
            key[index] = (0..<8).reduce(UInt8(0)) { ($0 << 1) | ((byte >> $1) & 1) }
        }
        var data = Data(count: 16)
        var written = 0
        let result = data.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            key.withUnsafeBytes { (secret: UnsafeRawBufferPointer) in
                challenge.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
                            secret.baseAddress, secret.count, nil, input.baseAddress, input.count,
                            output.baseAddress, output.count, &written)
                }
            }
        }
        guard result == kCCSuccess, written == data.count else { throw RFBFailure.authentication }
        return data
    }

    private func configure() async throws {
        // Little-endian 32 bpp / 24 depth true color, B G R unused on the wire.
        try await send(Data([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]))
        var encodings = Data([2, 0, 0, 4])
        encodings.rfbAppend(Int32(1))    // CopyRect
        encodings.rfbAppend(Int32(16))   // ZRLE (RFC 6143 §7.7.6)
        encodings.rfbAppend(Int32(0))    // Raw
        encodings.rfbAppend(Int32(-223)) // DesktopSize
        try await send(encodings)
    }

    private func request(_ display: RFBFramebuffer, incremental: Bool) async throws {
        var bytes = Data([3, incremental ? 1 : 0, 0, 0, 0, 0])
        bytes.rfbAppend(UInt16(display.width))
        bytes.rfbAppend(UInt16(display.height))
        try await send(bytes)
    }

    private func update(_ display: inout RFBFramebuffer) async throws -> (changed: Bool, resized: Bool) {
        let count = try await header(3).rfb16(1)
        guard count <= RFBLimit.rectangles else { throw RFBFailure.limit }
        var budget = RFBLimit.updateBytes
        var resized = false
        for index in 0..<count {
            let bytes = try await header(12)
            let rect = RFBRect(x: bytes.rfb16(0), y: bytes.rfb16(2), width: bytes.rfb16(4), height: bytes.rfb16(6))
            let encoding = Int32(bitPattern: bytes.rfb32(8))
            if encoding == -223 {
                guard index == count - 1 else { throw RFBFailure.protocolViolation }
                display = try display.resized(width: rect.width, height: rect.height)
                resized = true
                continue
            }
            guard display.contains(rect) else { throw RFBFailure.protocolViolation }
            budget -= rect.width * rect.height * 4
            guard budget >= 0 else { throw RFBFailure.limit }
            switch encoding {
            case 0:
                let rowBytes = rect.width * 4
                let rowsPerChunk = max(1, RFBLimit.chunk / rowBytes)
                for row in stride(from: 0, to: rect.height, by: rowsPerChunk) {
                    let rows = min(rowsPerChunk, rect.height - row)
                    let data = try await read(rows * rowBytes)
                    display.write(data, in: rect, row: row, rows: rows)
                }
            case 1:
                let source = try await header(4)
                try display.copy(to: rect, fromX: source.rfb16(0), fromY: source.rfb16(2))
            case 16:
                let lenHeader = try await header(4)
                let compressedLen = Int(lenHeader.rfb32(0))
                guard compressedLen >= 0, compressedLen <= RFBLimit.updateBytes else {
                    throw RFBFailure.limit
                }
                let compressed = try await read(compressedLen)
                let decodedPixels = try zrle.decodeRectangle(compressed: compressed, width: rect.width, height: rect.height)
                display.write(decodedPixels, in: rect, row: 0, rows: rect.height)
            default:
                throw RFBFailure.protocolViolation
            }
        }
        return (count != 0, resized)
    }

    private func armDeadline(_ duration: Duration) {
        clearDeadline()
        let generation = deadlineGeneration
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            await self?.expire(generation: generation)
        }
    }

    private func expire(generation: UInt64) {
        guard generation == deadlineGeneration else { return }
        timedOut = true
        connection.cancel()
    }

    private func clearDeadline() {
        deadlineGeneration &+= 1
        deadline?.cancel()
        deadline = nil
    }

    private func send(_ bytes: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: RFBFailure.network(error)) }
                else { continuation.resume() }
            })
        }
    }

    private func header(_ count: Int) async throws -> [UInt8] { Array(try await read(count)) }

    private func discard(_ count: Int) async throws {
        for position in stride(from: 0, to: count, by: RFBLimit.chunk) {
            _ = try await read(min(RFBLimit.chunk, count - position))
        }
    }

    private func read(_ count: Int) async throws -> Data {
        try Task.checkCancellation()
        guard !timedOut else { throw RFBFailure.timeout }
        if buffer.count - offset >= count {
            let start = buffer.startIndex + offset
            offset += count
            return buffer[start..<(start + count)]
        }
        var bytes = Data()
        bytes.reserveCapacity(count)
        bytes.append(contentsOf: buffer.dropFirst(offset))
        while bytes.count < count {
            guard !endOfStream else { throw RFBFailure.transport }
            let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, Bool), Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: RFBLimit.chunk) { data, _, complete, error in
                    if let error { continuation.resume(throwing: RFBFailure.network(error)) }
                    else { continuation.resume(returning: (data ?? Data(), complete)) }
                }
            }
            try Task.checkCancellation()
            guard !timedOut else { throw RFBFailure.timeout }
            buffer = result.0
            endOfStream = result.1
            offset = min(buffer.count, count - bytes.count)
            bytes.append(contentsOf: buffer.prefix(offset))
        }
        return bytes
    }
}

private struct RFBRect {
    let x: Int, y: Int, width: Int, height: Int
}

private struct RFBFramebuffer {
    let width: Int, height: Int
    private var pixels: Data

    init(width: Int, height: Int) throws {
        guard width > 0, height > 0 else { throw RFBFailure.protocolViolation }
        guard width <= RFBLimit.side, height <= RFBLimit.side, width * height <= RFBLimit.pixels else {
            throw RFBFailure.limit
        }
        self.width = width
        self.height = height
        pixels = Data(count: width * height * 4)
    }

    func contains(_ rect: RFBRect) -> Bool {
        rect.x >= 0 && rect.y >= 0 && rect.width > 0 && rect.height > 0 &&
        rect.x <= width - rect.width && rect.y <= height - rect.height
    }

    mutating func write(_ data: Data, in rect: RFBRect, row: Int, rows: Int) {
        let stride = width * 4
        let rowBytes = rect.width * 4
        let start = (rect.y + row) * stride + rect.x * 4
        pixels.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                guard let dst = target.baseAddress, let src = source.baseAddress else { return }
                if rowBytes == stride {
                    memcpy(dst + start, src, rows * rowBytes)
                } else {
                    for i in 0..<rows { memcpy(dst + start + i * stride, src + i * rowBytes, rowBytes) }
                }
            }
        }
    }

    mutating func copy(to rect: RFBRect, fromX x: Int, fromY y: Int) throws {
        guard contains(RFBRect(x: x, y: y, width: rect.width, height: rect.height)) else {
            throw RFBFailure.protocolViolation
        }
        let stride = width * 4
        let rowBytes = rect.width * 4
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            for i in 0..<rect.height {
                let row = rect.y > y ? rect.height - 1 - i : i
                memmove(base + (rect.y + row) * stride + rect.x * 4, base + (y + row) * stride + x * 4, rowBytes)
            }
        }
    }

    func resized(width: Int, height: Int) throws -> Self {
        var next = try Self(width: width, height: height)
        let copyWidth = min(width, self.width)
        let copyHeight = min(height, self.height)
        let row = RFBRect(x: 0, y: 0, width: copyWidth, height: copyHeight)
        if width == self.width {
            next.write(pixels.prefix(copyWidth * copyHeight * 4), in: row, row: 0, rows: copyHeight)
        } else {
            for y in 0..<copyHeight {
                let start = y * self.width * 4
                next.write(pixels[start..<(start + copyWidth * 4)], in: row, row: y, rows: 1)
            }
        }
        return next
    }

    func image() throws -> CGImage {
        let info = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: info, provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { throw RFBFailure.image }
        return image
    }
}
