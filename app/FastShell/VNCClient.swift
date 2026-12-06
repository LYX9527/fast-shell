import AppKit
import Carbon.HIToolbox
import CommonCrypto
import Network
import Observation
import os
import QuartzCore
import Security
import SwiftUI

// MARK: - Workbench

struct VNCWorkbench: View {
    let session: VNCSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    Label("VNC 远程桌面", systemImage: "display").fixedSize()
                    Image(systemName: "display").accessibilityLabel("VNC 远程桌面")
                }.font(.system(size: 12, weight: .semibold))
                Text(verbatim: session.endpoint)
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(PanelPalette.muted)
                    .lineLimit(1).truncationMode(.middle).help(session.endpoint)
                Spacer(minLength: 0)
                switch session.phase {
                case .idle:
                    WorkbenchAction("连接", primary: true, compact: true) { session.connect() }
                case .failed:
                    WorkbenchAction("重新连接", primary: true, compact: true) { session.connect() }
                case .connecting:
                    WorkbenchAction("取消", compact: true) { session.disconnect() }
                case .connected:
                    WorkbenchAction("断开连接", compact: true) { session.disconnect() }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Group {
                if session.requiresTLS {
                    if case .connected = session.phase {
                        Label("VNC 已使用经验证的 TLS 加密。", systemImage: "lock.shield")
                    } else {
                        Label("VNC 要求 TLS 并验证服务器证书。", systemImage: "lock.shield")
                    }
                } else {
                    Label("VNC 连接未加密。请仅通过可信网络或加密隧道使用。", systemImage: "lock.open")
                }
            }
            .font(.caption).foregroundStyle(session.requiresTLS ? PanelPalette.muted : PanelPalette.warning)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.bottom, 8)
            Rectangle().fill(PanelPalette.track).frame(height: 1).accessibilityHidden(true)
            if let frame = session.frame, let input = session.input {
                VNCDesktopSurface(image: frame, input: input)
                    .onDisappear { input.releaseAll() }
            } else {
                VStack(spacing: 10) {
                    switch session.phase {
                    case .idle:
                        Text("VNC 未连接")
                    case .connecting:
                        ProgressView().controlSize(.small)
                        Text("正在连接 VNC…")
                    case .connected:
                        ProgressView().controlSize(.small)
                        Text("等待远程画面…")
                    case .failed(let failure):
                        Image(systemName: "exclamationmark.circle")
                        Text(failure.caption).textSelection(.enabled)
                    }
                }
                .foregroundStyle(session.phase.isFailure ? PanelPalette.error : PanelPalette.muted)
                .padding(16).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PanelPalette.listing)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(PanelPalette.ink).background(PanelPalette.surface)
    }
}

private enum RFBFailure: Error, Equatable {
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
    fileprivate enum Phase {
        case idle, connecting, connected, failed(RFBFailure)
        var isFailure: Bool { if case .failed = self { true } else { false } }
    }

    private let host: String
    private let port: UInt16
    private let password: String?
    fileprivate let requiresTLS: Bool
    fileprivate var endpoint: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    fileprivate private(set) var phase: Phase = .idle
    fileprivate private(set) var frame: CGImage?
    fileprivate private(set) var input: VNCInput?
    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var worker: Task<Void, Never>?

    /// The workspace owns this reference. Hiding the workbench releases input but
    /// does not end the session. Pass nil only for explicitly passwordless profiles.
    init(host: String, port: UInt16, password: String?, requiresTLS: Bool) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        self.port = port
        self.password = password
        self.requiresTLS = requiresTLS
    }

    deinit {
        worker?.cancel()
        connection?.cancel()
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
                                                 hasPassword: password != nil)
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
                    }
                }
            } catch {
                guard let self, self.connection === connection else { return }
                self.disconnect()
                self.phase = .failed(error as? RFBFailure ?? .transport)
            }
        }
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
        phase = .idle
    }
}

// MARK: - RFB transport

private enum RFBTransport {
    static func connection(host: String, port: NWEndpoint.Port, requiresTLS: Bool, hasPassword: Bool) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        if requiresTLS {
            let expectedHost = host.hasSuffix(".") ? String(host.dropLast()) : host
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

private extension Data {
    mutating func rfbAppend<T: FixedWidthInteger>(_ value: T) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
    }
}

private actor RFBClient {
    enum Event: Sendable { case ready, frame(CGImage) }

    private let connection: NWConnection
    private let requiresTLS: Bool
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
                    case 3: // ServerCutText: drain bounded bytes; never bridge to the pasteboard.
                        let cut = try await header(7)
                        let length = Int(cut.rfb32(3))
                        guard length <= RFBLimit.cutText else { throw RFBFailure.limit }
                        try await discard(length)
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
        defer { key.withUnsafeMutableBytes { if let base = $0.baseAddress { _ = memset_s(base, $0.count, 0, $0.count) } } }
        for (index, byte) in password.utf8.prefix(8).enumerated() {
            key[index] = (0..<8).reduce(UInt8(0)) { ($0 << 1) | ((byte >> $1) & 1) }
        }
        var data = Data(count: 16)
        var written = 0
        let result = data.withUnsafeMutableBytes { output in
            key.withUnsafeBytes { secret in
                challenge.withUnsafeBytes { input in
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
        var encodings = Data([2, 0, 0, 3])
        encodings.rfbAppend(Int32(1))    // CopyRect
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

// MARK: - Bounded input queue

private struct VNCPixel: Equatable { let x: UInt16, y: UInt16 }

@MainActor
private final class VNCInput {
    private enum Packet {
        case key(UInt32, Bool)
        case pointer(VNCPixel, UInt8, motion: Bool)
    }

    private let connection: NWConnection
    private var pending: [Packet] = []
    private var sending = false
    private var finishing = false
    private var closed = false
    private var maxCoordinate = VNCPixel(x: 0, y: 0)
    private var lastPointer: VNCPixel?
    private var keys: [UInt16: UInt32] = [:]
    private(set) var buttons: UInt8 = 0

    init(connection: NWConnection) { self.connection = connection }

    func resize(width: Int, height: Int) {
        maxCoordinate = VNCPixel(x: UInt16(width - 1), y: UInt16(height - 1))
    }

    func keyDown(code: UInt16, symbol: UInt32, isRepeat: Bool = false) {
        if let held = keys[code] {
            if isRepeat { enqueue(.key(held, true)) }
        } else if !isRepeat && !finishing && !closed {
            // Keysyms, not physical key codes, identify keys on the wire.
            if !keys.values.contains(symbol) { enqueue(.key(symbol, true)) }
            keys[code] = symbol
        }
    }

    @discardableResult
    func keyUp(code: UInt16) -> Bool {
        guard let symbol = keys.removeValue(forKey: code) else { return false }
        if !keys.values.contains(symbol) { enqueue(.key(symbol, false)) }
        return true
    }

    func move(to point: VNCPixel) {
        guard point != lastPointer else { return }
        lastPointer = point
        enqueue(.pointer(point, buttons, motion: true))
    }

    func button(_ mask: UInt8, down: Bool, at point: VNCPixel) {
        let next = down ? buttons | mask : buttons & ~mask
        guard next != buttons else { return }
        buttons = next
        lastPointer = point
        enqueue(.pointer(point, buttons, motion: false))
    }

    func scroll(_ mask: UInt8, at point: VNCPixel) {
        lastPointer = point
        enqueue(.pointer(point, buttons | mask, motion: false))
        enqueue(.pointer(point, buttons, motion: false))
    }

    func releaseAll() {
        // Release ordinary keys before modifiers so remote shortcuts aren't left half-held.
        func order(_ symbol: UInt32) -> (Int, UInt32) { ((0xffe1...0xffee).contains(symbol) ? 1 : 0, symbol) }
        for symbol in Set(keys.values).sorted(by: { order($0) < order($1) }) {
            enqueue(.key(symbol, false))
        }
        keys.removeAll()
        if buttons != 0, let lastPointer {
            buttons = 0
            enqueue(.pointer(lastPointer, 0, motion: false))
        }
        lastPointer = nil
    }

    func finish(worker: Task<Void, Never>?) {
        guard !finishing else { return }
        releaseAll()
        finishing = true
        if !sending && pending.isEmpty {
            close()
            worker?.cancel()
        } else {
            // Give releases a short chance to drain, but never keep an old socket
            // or its waiting reader alive indefinitely after the workbench closes.
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                close()
                worker?.cancel()
            }
        }
    }

    private func enqueue(_ packet: Packet) {
        guard !finishing, !closed else { return }
        if case .pointer(_, _, motion: true) = packet, case .pointer(_, _, motion: true)? = pending.last {
            pending[pending.count - 1] = packet
        } else {
            guard pending.count < 512 else { close(); return }
            pending.append(packet)
        }
        flush()
    }

    private func flush() {
        guard !closed, !sending else { return }
        guard !pending.isEmpty else { if finishing { close() }; return }
        var data = Data()
        data.reserveCapacity(8 * pending.count)
        for packet in pending {
            switch packet {
            case .key(let symbol, let down):
                data.append(contentsOf: [4, down ? 1 : 0, 0, 0])
                data.rfbAppend(symbol)
            case .pointer(let point, let mask, _):
                data.append(contentsOf: [5, mask])
                data.rfbAppend(min(point.x, maxCoordinate.x))
                data.rfbAppend(min(point.y, maxCoordinate.y))
            }
        }
        pending.removeAll(keepingCapacity: true)
        sending = true
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.sending = false
                if error != nil { self.close() }
                else { self.flush() }
            }
        })
    }

    private func close() {
        guard !closed else { return }
        closed = true
        pending.removeAll()
        connection.cancel()
    }
}

// MARK: - Desktop presentation and AppKit focus

private struct VNCDesktopSurface: NSViewRepresentable {
    let image: CGImage
    let input: VNCInput

    func makeNSView(context: Context) -> Desktop { Desktop(frame: .zero) }

    func updateNSView(_ view: Desktop, context: Context) {
        view.setAccessibilityLabel(WorkbenchLocalization.string("VNC 远程桌面", locale: context.environment.locale))
        view.update(image: image, input: input)
    }

    static func dismantleNSView(_ view: Desktop, coordinator: ()) { view.detach() }

    final class Desktop: NSView {
        private let bitmap = CALayer()
        private var image: CGImage?
        private var input: VNCInput?
        private var area: NSTrackingArea?
        private var dragMonitor: Any?
        private var wheelX: CGFloat = 0
        private var wheelY: CGFloat = 0

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = CGColor(gray: 0, alpha: 1)
            layer?.masksToBounds = true
            bitmap.contentsGravity = .resizeAspect
            layer?.addSublayer(bitmap)
            setAccessibilityElement(true)
            setAccessibilityRole(.image)
        }

        required init?(coder: NSCoder) { nil }
        override var isFlipped: Bool { true }
        override var isOpaque: Bool { true }
        override var acceptsFirstResponder: Bool { input != nil }
        override func menu(for event: NSEvent) -> NSMenu? { nil }

        func update(image: CGImage, input: VNCInput) {
            if self.input !== input { releaseInput(); self.input = input }
            guard self.image !== image else { return }
            self.image = image
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bitmap.contents = image
            CATransaction.commit()
        }

        override func setFrameSize(_ newSize: NSSize) {
            if frame.size != newSize { needsLayout = true }
            super.setFrameSize(newSize)
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bitmap.frame = layer?.bounds ?? bounds
            CATransaction.commit()
        }

        private var focused: Bool {
            guard let window else { return false }
            return input != nil && window.firstResponder === self && window.isKeyWindow && NSApp.isActive &&
                window.attachedSheet == nil && !isHiddenOrHasHiddenAncestor
        }

        func detach() {
            releaseInput()
            input = nil
            image = nil
            bitmap.contents = nil
            NotificationCenter.default.removeObserver(self)
        }

        override func resignFirstResponder() -> Bool {
            releaseInput()
            return super.resignFirstResponder()
        }

        override func viewDidHide() {
            releaseInput()
            super.viewDidHide()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            releaseInput()
            NotificationCenter.default.removeObserver(self)
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.willBeginSheetNotification] {
                center.addObserver(self, selector: #selector(releaseInput), name: name, object: window)
            }
            center.addObserver(self, selector: #selector(releaseInput), name: NSApplication.didResignActiveNotification, object: NSApp)
        }

        @objc private func releaseInput() {
            input?.releaseAll()
            stopDragMonitor()
            wheelX = 0
            wheelY = 0
        }

        // MARK: Pointer

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseMoved, .activeInKeyWindow], owner: self)
            addTrackingArea(area)
            self.area = area
        }

        private func pixel(for event: NSEvent, clamp: Bool = false) -> VNCPixel? {
            guard let image, let window, bounds.width > 0, bounds.height > 0 else { return nil }
            let local: NSPoint
            if event.window === window {
                local = event.locationInWindow
            } else {
                let screen = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
                local = window.convertPoint(fromScreen: screen)
            }
            let point = convert(local, from: nil)
            let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
            let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
            let rect = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
            guard point.x.isFinite, point.y.isFinite, scale > 0, clamp || rect.contains(point) else { return nil }
            func coordinate(_ delta: CGFloat, pixels: Int) -> UInt16 { UInt16(min(CGFloat(pixels - 1), max(0, delta / scale))) }
            return VNCPixel(x: coordinate(point.x - rect.minX, pixels: image.width),
                            y: coordinate(point.y - rect.minY, pixels: image.height))
        }

        private static func mask(for event: NSEvent) -> UInt8? {
            switch event.buttonNumber {
            case 0: 1 // left
            case 1: 4 // right
            case 2: 2 // middle
            default: nil
            }
        }

        override func mouseMoved(with event: NSEvent) {
            if focused, let point = pixel(for: event) { input?.move(to: point) }
        }

        override func mouseDown(with event: NSEvent) { press(event) }
        override func rightMouseDown(with event: NSEvent) { press(event) }
        override func otherMouseDown(with event: NSEvent) { press(event) }

        private func press(_ event: NSEvent) {
            guard let mask = Self.mask(for: event), let point = pixel(for: event), let window,
                  window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor,
                  window.firstResponder === self || window.makeFirstResponder(self), focused else { return }
            syncModifiers(event)
            input?.button(mask, down: true, at: point)
            startDragMonitor()
        }

        override func mouseDragged(with event: NSEvent) { _ = dragOrRelease(event) }
        override func rightMouseDragged(with event: NSEvent) { _ = dragOrRelease(event) }
        override func otherMouseDragged(with event: NSEvent) { _ = dragOrRelease(event) }
        override func mouseUp(with event: NSEvent) { _ = dragOrRelease(event) }
        override func rightMouseUp(with event: NSEvent) { _ = dragOrRelease(event) }
        override func otherMouseUp(with event: NSEvent) { _ = dragOrRelease(event) }

        private func startDragMonitor() {
            guard dragMonitor == nil else { return }
            // Right/other drag and up may be delivered over another workbench control.
            dragMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .rightMouseDragged,
                .otherMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp]) { [weak self] event in
                    let consumed = MainActor.assumeIsolated { self?.dragOrRelease(event) == true }
                    return consumed ? nil : event
            }
        }

        private func stopDragMonitor() {
            if let dragMonitor { NSEvent.removeMonitor(dragMonitor); self.dragMonitor = nil }
        }

        private func dragOrRelease(_ event: NSEvent) -> Bool {
            guard let mask = Self.mask(for: event), let input, input.buttons & mask != 0 else { return false }
            guard focused, let point = pixel(for: event, clamp: true) else { releaseInput(); return true }
            switch event.type {
            case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: input.move(to: point)
            default:
                input.button(mask, down: false, at: point)
                if input.buttons == 0 { stopDragMonitor() }
            }
            return true
        }

        override func scrollWheel(with event: NSEvent) {
            guard focused, let input, let point = pixel(for: event) else { return }
            syncModifiers(event)
            if event.phase.contains(.began) { wheelX = 0; wheelY = 0 }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 / 32 : 1
            let x = Self.notches(event.scrollingDeltaX * scale, remainder: &wheelX)
            let y = Self.notches(event.scrollingDeltaY * scale, remainder: &wheelY)
            for _ in 0..<abs(y) { input.scroll(y > 0 ? 8 : 16, at: point) }
            for _ in 0..<abs(x) { input.scroll(x > 0 ? 32 : 64, at: point) }
        }

        private static func notches(_ delta: CGFloat, remainder: inout CGFloat) -> Int {
            guard delta.isFinite else { return 0 }
            let accumulated = min(8, max(-8, delta)) + remainder
            let count = Int(accumulated)
            remainder = accumulated - CGFloat(count)
            return count
        }

        // MARK: Keyboard

        override func keyDown(with event: NSEvent) {
            // Command shortcuts belong to FastShell/macOS, not the remote desktop.
            guard focused, !event.modifierFlags.contains(.command), let symbol = Self.keysym(for: event) else {
                super.keyDown(with: event)
                return
            }
            syncModifiers(event)
            input?.keyDown(code: event.keyCode, symbol: symbol, isRepeat: event.isARepeat)
        }

        override func keyUp(with event: NSEvent) {
            if input?.keyUp(code: event.keyCode) != true { super.keyUp(with: event) }
        }

        override func flagsChanged(with event: NSEvent) {
            guard focused else { super.flagsChanged(with: event); return }
            syncModifiers(event)
            if Int(event.keyCode) == kVK_CapsLock {
                input?.keyDown(code: event.keyCode, symbol: 0xffe5)
                input?.keyUp(code: event.keyCode)
            }
        }

        private func syncModifiers(_ event: NSEvent) {
            guard let input else { return }
            let flags = event.modifierFlags
            let localShortcut = flags.contains(.command)
            for (flag, left, right, leftMask, rightMask, symbol) in Self.modifiers {
                // NX_DEVICE* low bits split the aggregate AppKit modifier by side.
                let active = flags.contains(flag) && !localShortcut
                let rightDown = active && flags.rawValue & rightMask != 0
                let leftDown = active && (flags.rawValue & leftMask != 0 || !rightDown)
                if !leftDown { input.keyUp(code: left) }
                if !rightDown { input.keyUp(code: right) }
                if leftDown { input.keyDown(code: left, symbol: symbol) }
                if rightDown { input.keyDown(code: right, symbol: symbol + 1) }
            }
        }

        private static let modifiers: [(NSEvent.ModifierFlags, UInt16, UInt16, UInt, UInt, UInt32)] = [
            (.shift, UInt16(kVK_Shift), UInt16(kVK_RightShift), 0x0002, 0x0004, 0xffe1),
            (.control, UInt16(kVK_Control), UInt16(kVK_RightControl), 0x0001, 0x2000, 0xffe3),
            (.option, UInt16(kVK_Option), UInt16(kVK_RightOption), 0x0020, 0x0040, 0xffe9),
        ]

        private static let special: [Int: UInt32] = [
            kVK_ANSI_KeypadEnter: 0xff8d, kVK_Return: 0xff0d, kVK_Tab: 0xff09,
            kVK_ForwardDelete: 0xffff, kVK_Delete: 0xff08, kVK_Escape: 0xff1b,
            kVK_PageUp: 0xff55, kVK_PageDown: 0xff56, kVK_Home: 0xff50, kVK_End: 0xff57,
            kVK_LeftArrow: 0xff51, kVK_UpArrow: 0xff52, kVK_RightArrow: 0xff53, kVK_DownArrow: 0xff54,
            kVK_F1: 0xffbe, kVK_F2: 0xffbf, kVK_F3: 0xffc0, kVK_F4: 0xffc1, kVK_F5: 0xffc2,
            kVK_F6: 0xffc3, kVK_F7: 0xffc4, kVK_F8: 0xffc5, kVK_F9: 0xffc6, kVK_F10: 0xffc7,
            kVK_F11: 0xffc8, kVK_F12: 0xffc9, kVK_F13: 0xffca, kVK_F14: 0xffcb, kVK_F15: 0xffcc,
            kVK_F16: 0xffcd, kVK_F17: 0xffce, kVK_F18: 0xffcf, kVK_F19: 0xffd0, kVK_F20: 0xffd1,
            kVK_ANSI_Keypad0: 0xffb0, kVK_ANSI_Keypad1: 0xffb1, kVK_ANSI_Keypad2: 0xffb2,
            kVK_ANSI_Keypad3: 0xffb3, kVK_ANSI_Keypad4: 0xffb4, kVK_ANSI_Keypad5: 0xffb5,
            kVK_ANSI_Keypad6: 0xffb6, kVK_ANSI_Keypad7: 0xffb7, kVK_ANSI_Keypad8: 0xffb8,
            kVK_ANSI_Keypad9: 0xffb9, kVK_ANSI_KeypadDecimal: 0xffae, kVK_ANSI_KeypadPlus: 0xffab,
            kVK_ANSI_KeypadMinus: 0xffad, kVK_ANSI_KeypadMultiply: 0xffaa, kVK_ANSI_KeypadDivide: 0xffaf,
            kVK_ANSI_KeypadEquals: 0xffbd, kVK_ANSI_KeypadClear: 0xff0b,
        ]

        private static func keysym(for event: NSEvent) -> UInt32? {
            if let symbol = special[Int(event.keyCode)] { return symbol }
            guard let characters = event.charactersIgnoringModifiers?.precomposedStringWithCanonicalMapping.unicodeScalars,
                  characters.count == 1, let value = characters.first?.value, value >= 0x20,
                  !(0x7f...0x9f).contains(value), !(0xf700...0xf8ff).contains(value) else { return nil }
            return value <= 0xff ? value : 0x0100_0000 | value
        }
    }
}
