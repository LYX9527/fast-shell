import Compression
import Foundation
import Network
import Security
import WorkbenchConnectors
import zlib

struct GRPCEndpointOptions: Sendable {
    var host: String
    var port: UInt16
    var useTLS: Bool
    var tlsServerName: String?
    var insecureSkipTLSVerify: Bool = false
    var customCAPEM: String? = nil
    var timeoutSeconds: Double = 30
    var routedViaTunnel: Bool = false

    static func parseTarget(_ raw: String, defaultTLS: Bool) throws -> (host: String, port: UInt16, useTLS: Bool) {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var tls = defaultTLS
        if clean.lowercased().hasPrefix("grpcs://") || clean.lowercased().hasPrefix("https://") {
            tls = true
            clean = clean.components(separatedBy: "://").dropFirst().joined(separator: "://")
        } else if clean.lowercased().hasPrefix("grpc://") || clean.lowercased().hasPrefix("http://") {
            tls = false
            clean = clean.components(separatedBy: "://").dropFirst().joined(separator: "://")
        }
        if let slash = clean.firstIndex(of: "/") {
            clean = String(clean[..<slash])
        }
        guard let colon = clean.lastIndex(of: ":") else {
            guard !clean.isEmpty else {
                throw APIProblem(localized: "请输入有效的 gRPC 服务地址（host:port）。")
            }
            return (clean, tls ? 443 : 50051, tls)
        }
        let hostPart = String(clean[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let portStr = String(clean[clean.index(after: colon)...])
        guard !hostPart.isEmpty, let port = UInt16(portStr), port > 0 else {
            throw APIProblem(localized: "请输入有效的 gRPC 主机与端口（例如 127.0.0.1:50051）。")
        }
        return (hostPart, port, tls)
    }
}

struct GRPCRawResponse: Sendable {
    var httpStatus: Int
    var grpcStatus: Int
    var grpcMessage: String
    var responseHeaders: [(String, String)]
    var trailers: [(String, String)]
    var frames: [Data]
    var elapsedMs: Int
}

/// Pure-Swift HTTP/2 (`h2` & `h2c`) + 5-byte gRPC Length-Prefixed-Message client over `NWConnection`.
enum GRPCHTTP2Client {
    private static let connectionPreface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)

    static func invoke(
        endpoint: GRPCEndpointOptions,
        authority: String,
        path: String,
        metadata: [(String, String)],
        requestFrames: [Data]
    ) async throws -> GRPCRawResponse {
        let start = ContinuousClock.now
        let conn = try makeConnection(endpoint: endpoint)
        defer { conn.cancel() }

        return try await withThrowingTaskGroup(of: GRPCRawResponse.self) { group in
            group.addTask {
                try await performExchange(
                    conn: conn,
                    endpoint: endpoint,
                    authority: authority,
                    path: path,
                    metadata: metadata,
                    requestFrames: requestFrames,
                    start: start
                )
            }
            group.addTask {
                try await Task.sleep(for: .seconds(max(3, endpoint.timeoutSeconds)))
                conn.cancel()
                throw APIProblem(localized: "gRPC 请求超时（\(Int(endpoint.timeoutSeconds)) 秒）。")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    private static func makeConnection(endpoint: GRPCEndpointOptions) throws -> NWConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: endpoint.port) else {
            throw APIProblem(localized: "无效的 gRPC 端口号。")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true

        let params: NWParameters
        if endpoint.useTLS {
            let tls = NWProtocolTLS.Options()
            let sec = tls.securityProtocolOptions
            sec_protocol_options_add_tls_application_protocol(sec, "h2")
            if let sni = endpoint.tlsServerName, !sni.isEmpty {
                sec_protocol_options_set_tls_server_name(sec, sni)
            }
            let customRoots = Self.parseCAPEMCertificates(endpoint.customCAPEM)
            if endpoint.insecureSkipTLSVerify || !customRoots.isEmpty {
                let skipAll = endpoint.insecureSkipTLSVerify
                let verifyQueue = DispatchQueue(label: "com.fastshell.grpc.tls")
                sec_protocol_options_set_verify_block(sec, { _, trustRef, complete in
                    if skipAll {
                        complete(true)
                        return
                    }
                    let secTrust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                    SecTrustSetAnchorCertificates(secTrust, customRoots as CFArray)
                    SecTrustSetAnchorCertificatesOnly(secTrust, true)
                    complete(SecTrustEvaluateWithError(secTrust, nil))
                }, verifyQueue)
            }
            params = NWParameters(tls: tls, tcp: tcp)
        } else {
            params = NWParameters(tls: nil, tcp: tcp)
        }

        return NWConnection(host: NWEndpoint.Host(endpoint.host), port: nwPort, using: params)
    }

    private struct H2ExchangeState {
        static let defaultWindowSize = 65_535
        static let defaultMaxFrameSize = 16_384

        var peerInitialWindowSize: Int = defaultWindowSize
        var connectionSendWindow: Int = defaultWindowSize
        var streamSendWindow: Int = defaultWindowSize
        var peerMaxFrameSize: Int = defaultMaxFrameSize

        var hpack = GRPCHPACKDecoder()
        var httpStatus = 200
        var responseHeaders: [(String, String)] = []
        var trailers: [(String, String)] = []
        var streamData = Data()
        var receivedInitialHeaders = false
        var streamEnded = false
        var pendingHeaderBlock = Data()
        var pendingHeaderEndStream = false
    }

    private static func performExchange(
        conn: NWConnection,
        endpoint: GRPCEndpointOptions,
        authority: String,
        path: String,
        metadata: [(String, String)],
        requestFrames: [Data],
        start: ContinuousClock.Instant
    ) async throws -> GRPCRawResponse {
        try await waitReady(conn)

        // 1. Send HTTP/2 Client Preface + Initial SETTINGS + Connection WINDOW_UPDATE + Stream 1 HEADERS
        var initBatch = Data()
        initBatch.append(connectionPreface)
        initBatch.append(buildFrame(type: 0x04, flags: 0x00, streamID: 0, payload: Data())) // Empty SETTINGS
        var winIncrement = UInt32(4 * 1024 * 1024).bigEndian
        initBatch.append(buildFrame(type: 0x08, flags: 0x00, streamID: 0, payload: withUnsafeBytes(of: &winIncrement) { Data($0) }))

        var reqHeaders: [(String, String)] = [
            (":method", "POST"),
            (":scheme", endpoint.useTLS ? "https" : "http"),
            (":path", path.hasPrefix("/") ? path : "/\(path)"),
            (":authority", authority),
            ("content-type", "application/grpc"),
            ("te", "trailers"),
            ("grpc-accept-encoding", "identity,gzip"),
            ("user-agent", "fastshell-grpc/1.0")
        ]
        for (k, v) in metadata where !k.isEmpty && !k.hasPrefix(":") {
            reqHeaders.append((k.lowercased(), v))
        }
        let hpackBlock = GRPCHPACKDecoder.encodeRequestHeaders(reqHeaders)
        // END_HEADERS = 0x04
        initBatch.append(buildFrame(type: 0x01, flags: 0x04, streamID: 1, payload: hpackBlock))

        var framedPayload = Data()
        for msg in requestFrames {
            framedPayload.append(packGRPCFrame(msg))
        }

        if framedPayload.isEmpty {
            initBatch.append(buildFrame(type: 0x00, flags: 0x01, streamID: 1, payload: Data()))
        }
        try await sendBytes(conn, data: initBatch)

        var state = H2ExchangeState()

        // 2. Flow-controlled DATA transmission respecting peer SETTINGS_INITIAL_WINDOW_SIZE & WINDOW_UPDATE (stream 0 + stream 1)
        if !framedPayload.isEmpty {
            var sendOffset = 0
            while sendOffset < framedPayload.count && !state.streamEnded {
                let availableWindow = min(state.connectionSendWindow, state.streamSendWindow)
                if availableWindow <= 0 {
                    // Send window exhausted; read peer frames (SETTINGS / WINDOW_UPDATE / PING / early trailers) until window opens.
                    try await readAndProcessOneFrame(conn: conn, state: &state)
                    continue
                }
                var outBatch = Data()
                var budget = availableWindow
                let maxFrame = max(H2ExchangeState.defaultMaxFrameSize, min(state.peerMaxFrameSize, 262_144))
                while sendOffset < framedPayload.count && budget > 0 {
                    let chunkLen = min(framedPayload.count - sendOffset, min(maxFrame, budget))
                    let nextOffset = sendOffset + chunkLen
                    let isLast = (nextOffset == framedPayload.count)
                    let slice = Data(framedPayload[sendOffset..<nextOffset])
                    outBatch.append(buildFrame(type: 0x00, flags: isLast ? 0x01 : 0x00, streamID: 1, payload: slice))
                    sendOffset = nextOffset
                    budget -= chunkLen
                    state.connectionSendWindow -= chunkLen
                    state.streamSendWindow -= chunkLen
                }
                if !outBatch.isEmpty {
                    try await sendBytes(conn, data: outBatch)
                }
            }
        }

        // 3. Read remaining HTTP/2 frames until Stream 1 reaches END_STREAM (or RST_STREAM / GOAWAY)
        while !state.streamEnded {
            try await readAndProcessOneFrame(conn: conn, state: &state)
        }

        let allMeta = state.trailers + state.responseHeaders
        let grpcStatusStr = allMeta.first(where: { $0.0 == "grpc-status" })?.1
        let grpcStatus = grpcStatusStr.flatMap(Int.init) ?? (state.httpStatus == 200 ? 0 : 2)
        let rawMsg = allMeta.first(where: { $0.0 == "grpc-message" })?.1 ?? ""
        let grpcMessage = rawMsg.removingPercentEncoding ?? rawMsg
        let encoding = (state.responseHeaders.first(where: { $0.0 == "grpc-encoding" })?.1 ?? "identity").lowercased()

        let unpackedFrames = try unpackGRPCFrames(state.streamData, encoding: encoding)
        let elapsed = ContinuousClock.now - start
        let elapsedMs = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)

        return GRPCRawResponse(
            httpStatus: state.httpStatus,
            grpcStatus: grpcStatus,
            grpcMessage: grpcMessage,
            responseHeaders: state.responseHeaders,
            trailers: state.trailers,
            frames: unpackedFrames,
            elapsedMs: max(1, elapsedMs)
        )
    }

    private static func readAndProcessOneFrame(
        conn: NWConnection,
        state: inout H2ExchangeState
    ) async throws {
        let headerBuf = try await readExact(conn, length: 9)
        let length = (Int(headerBuf[0]) << 16) | (Int(headerBuf[1]) << 8) | Int(headerBuf[2])
        let frameType = headerBuf[3]
        let flags = headerBuf[4]
        let streamID = ((UInt32(headerBuf[5]) & 0x7F) << 24)
            | (UInt32(headerBuf[6]) << 16)
            | (UInt32(headerBuf[7]) << 8)
            | UInt32(headerBuf[8])
        let payload = length > 0 ? try await readExact(conn, length: length) : Data()

        switch frameType {
        case 0x04: // SETTINGS
            if (flags & 0x01) == 0 {
                // Parse peer SETTINGS pairs (6 bytes each: UInt16 identifier, UInt32 value)
                var pos = 0
                let bytes = Array(payload)
                while pos + 6 <= bytes.count {
                    let id = (UInt16(bytes[pos]) << 8) | UInt16(bytes[pos + 1])
                    let val = (UInt32(bytes[pos + 2]) << 24)
                        | (UInt32(bytes[pos + 3]) << 16)
                        | (UInt32(bytes[pos + 4]) << 8)
                        | UInt32(bytes[pos + 5])
                    pos += 6
                    switch id {
                    case 0x04: // SETTINGS_INITIAL_WINDOW_SIZE (RFC 7540 §6.9.2)
                        guard val <= 0x7FFF_FFFF else {
                            throw APIProblem("gRPC HTTP/2 协议错误：服务端 SETTINGS_INITIAL_WINDOW_SIZE 溢出 (\(val))。")
                        }
                        let newInitial = Int(val)
                        let delta = newInitial - state.peerInitialWindowSize
                        state.peerInitialWindowSize = newInitial
                        state.streamSendWindow += delta
                    case 0x05: // SETTINGS_MAX_FRAME_SIZE
                        if (16_384...16_777_215).contains(Int(val)) {
                            state.peerMaxFrameSize = Int(val)
                        }
                    default:
                        break
                    }
                }
                // Send SETTINGS ACK
                try await sendBytes(conn, data: buildFrame(type: 0x04, flags: 0x01, streamID: 0, payload: Data()))
            }
        case 0x08: // WINDOW_UPDATE (RFC 7540 §6.9)
            if payload.count == 4 {
                let b0 = UInt32(payload[payload.startIndex]) & 0x7F
                let b1 = UInt32(payload[payload.startIndex + 1])
                let b2 = UInt32(payload[payload.startIndex + 2])
                let b3 = UInt32(payload[payload.startIndex + 3])
                let increment = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
                if increment > 0 {
                    if streamID == 0 {
                        state.connectionSendWindow = min(Int(Int32.max), state.connectionSendWindow + increment)
                    } else if streamID == 1 {
                        state.streamSendWindow = min(Int(Int32.max), state.streamSendWindow + increment)
                    }
                }
            }
        case 0x06: // PING
            if (flags & 0x01) == 0 && payload.count == 8 {
                try await sendBytes(conn, data: buildFrame(type: 0x06, flags: 0x01, streamID: 0, payload: payload))
            }
        case 0x01, 0x09: // HEADERS or CONTINUATION
            if streamID == 1 {
                var slice = payload
                if frameType == 0x01 {
                    state.pendingHeaderBlock.removeAll()
                    state.pendingHeaderEndStream = (flags & 0x01) != 0
                    var padLen = 0
                    var idx = 0
                    if (flags & 0x08) != 0 && idx < slice.count {
                        padLen = Int(slice[slice.startIndex + idx]); idx += 1
                    }
                    if (flags & 0x20) != 0 { idx += 5 } // Priority
                    let endIdx = max(idx, slice.count - padLen)
                    slice = Data(slice[(slice.startIndex + idx)..<(slice.startIndex + endIdx)])
                }
                state.pendingHeaderBlock.append(slice)
                if (flags & 0x04) != 0 { // END_HEADERS
                    let decoded = state.hpack.decode(state.pendingHeaderBlock)
                    state.pendingHeaderBlock.removeAll()
                    if !state.receivedInitialHeaders {
                        state.receivedInitialHeaders = true
                        for (k, v) in decoded {
                            if k == ":status", let code = Int(v) { state.httpStatus = code }
                            else { state.responseHeaders.append((k, v)) }
                        }
                    } else {
                        state.trailers.append(contentsOf: decoded)
                    }
                    if state.pendingHeaderEndStream { state.streamEnded = true }
                }
            }
        case 0x00: // DATA
            if streamID == 1 {
                var slice = payload
                if (flags & 0x08) != 0, let first = slice.first {
                    let pad = Int(first)
                    if 1 + pad <= slice.count {
                        slice = Data(slice.dropFirst().dropLast(pad))
                    }
                }
                state.streamData.append(slice)
                if !slice.isEmpty {
                    var inc = UInt32(slice.count).bigEndian
                    let wu = withUnsafeBytes(of: &inc) { Data($0) }
                    try? await sendBytes(
                        conn,
                        data: buildFrame(type: 0x08, flags: 0, streamID: 0, payload: wu)
                            + buildFrame(type: 0x08, flags: 0, streamID: 1, payload: wu)
                    )
                }
                if (flags & 0x01) != 0 { state.streamEnded = true }
            }
        case 0x03: // RST_STREAM
            if streamID == 1 {
                let errCode = parseH2ErrorCode(payload, offset: 0)
                throw APIProblem("gRPC 服务端重置了 HTTP/2 流 (RST_STREAM: \(errCode))。")
            }
        case 0x07: // GOAWAY
            if !state.streamEnded && state.streamData.isEmpty && !state.receivedInitialHeaders {
                let errCode = parseH2ErrorCode(payload, offset: 4)
                throw APIProblem("gRPC 服务端关闭连接 (HTTP/2 GOAWAY: \(errCode))。")
            }
            state.streamEnded = true
        default:
            break
        }
    }

    private static func parseH2ErrorCode(_ payload: Data, offset: Int) -> String {
        guard payload.count >= offset + 4 else { return "UNKNOWN" }
        let s = payload.startIndex + offset
        let code = (UInt32(payload[s]) << 24)
            | (UInt32(payload[s + 1]) << 16)
            | (UInt32(payload[s + 2]) << 8)
            | UInt32(payload[s + 3])
        return switch code {
        case 0x00: "NO_ERROR"
        case 0x01: "PROTOCOL_ERROR"
        case 0x02: "INTERNAL_ERROR"
        case 0x03: "FLOW_CONTROL_ERROR"
        case 0x04: "SETTINGS_TIMEOUT"
        case 0x05: "STREAM_CLOSED"
        case 0x06: "FRAME_SIZE_ERROR"
        case 0x07: "REFUSED_STREAM"
        case 0x08: "CANCEL"
        case 0x09: "COMPRESSION_ERROR"
        case 0x0A: "CONNECT_ERROR"
        case 0x0B: "ENHANCE_YOUR_CALM"
        case 0x0C: "INADEQUATE_SECURITY"
        case 0x0D: "HTTP_1_1_REQUIRED"
        default: String(format: "0x%02X", code)
        }
    }

    // MARK: - gRPC 5-Byte Length-Prefixed Framing

    static func packGRPCFrame(_ message: Data) -> Data {
        var out = Data(capacity: 5 + message.count)
        out.append(0x00) // Uncompressed
        var len = UInt32(message.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(message)
        return out
    }

    static func unpackGRPCFrames(_ data: Data, encoding: String) throws -> [Data] {
        let bytes = Array(data)
        var offset = 0
        var frames: [Data] = []
        while offset + 5 <= bytes.count {
            let compressedFlag = bytes[offset]
            let len = (Int(bytes[offset + 1]) << 24)
                | (Int(bytes[offset + 2]) << 16)
                | (Int(bytes[offset + 3]) << 8)
                | Int(bytes[offset + 4])
            offset += 5
            guard len >= 0, offset + len <= bytes.count else { break }
            let rawMsg = Data(bytes[offset..<(offset + len)])
            offset += len
            if compressedFlag == 1 && encoding.contains("gzip") {
                frames.append(gunzip(rawMsg) ?? rawMsg)
            } else {
                frames.append(rawMsg)
            }
        }
        return frames
    }

    private static func gunzip(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        var output = Data(capacity: data.count * 2), chunk = [UInt8](repeating: 0, count: 16_384)
        let ok: Bool = data.withUnsafeBytes { (rawBuf: UnsafeRawBufferPointer) -> Bool in
            guard let base = rawBuf.bindMemory(to: Bytef.self).baseAddress else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: base); stream.avail_in = uInt(data.count)
            while true {
                let status = chunk.withUnsafeMutableBufferPointer { outBuf -> Int32 in
                    stream.next_out = outBuf.baseAddress; stream.avail_out = uInt(16_384)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = 16_384 - Int(stream.avail_out)
                if produced > 0 { output.append(chunk, count: produced) }
                if status == Z_STREAM_END { return true }
                if status != Z_OK || output.count > 32 * 1024 * 1024 { return false }
            }
        }
        return ok ? output : nil
    }

    private static func buildFrame(type: UInt8, flags: UInt8, streamID: UInt32, payload: Data) -> Data {
        let len = payload.count, sid = streamID & 0x7FFF_FFFF
        var out = Data([
            UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF),
            type, flags,
            UInt8((sid >> 24) & 0xFF), UInt8((sid >> 16) & 0xFF), UInt8((sid >> 8) & 0xFF), UInt8(sid & 0xFF)
        ])
        out.append(payload)
        return out
    }

    // MARK: - NWConnection Async Helpers

    private static func waitReady(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func fire(_ body: () -> Void) {
                    lock.lock(); defer { lock.unlock() }
                    guard !done else { return }
                    done = true
                    body()
                }
            }
            let gate = ResumeGate()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.fire { cont.resume() }
                case let .failed(err):
                    gate.fire { cont.resume(throwing: APIProblem(localized: "gRPC 连接失败：\(err.localizedDescription)")) }
                case .cancelled:
                    gate.fire { cont.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            conn.start(queue: DispatchQueue(label: "com.fastshell.grpc.io"))
        }
    }

    private static func sendBytes(_ conn: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) }
                else { cont.resume() }
            })
        }
    }

    private static func readExact(_ conn: NWConnection, length: Int) async throws -> Data {
        var accumulated = Data(capacity: length)
        while accumulated.count < length {
            let needed = length - accumulated.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: needed) { data, _, isComplete, err in
                    if let err {
                        cont.resume(throwing: err)
                    } else if let data, !data.isEmpty {
                        cont.resume(returning: data)
                    } else if isComplete {
                        cont.resume(throwing: APIProblem(localized: "gRPC 连接已由对端关闭（若目标未开启 TLS 请切换为 h2c 明文模式）。"))
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            accumulated.append(chunk)
        }
        return accumulated
    }

    private static func parseCAPEMCertificates(_ pem: String?) -> [SecCertificate] {
        guard let pem, !pem.isEmpty else { return [] }
        let beginMarker = "-----BEGIN CERTIFICATE-----"
        let endMarker = "-----END CERTIFICATE-----"
        var certs: [SecCertificate] = []
        var remainder = pem[...]
        while let start = remainder.range(of: beginMarker),
              let end = remainder[start.upperBound...].range(of: endMarker) {
            let b64 = remainder[start.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
            if let der = Data(base64Encoded: String(b64)), let cert = SecCertificateCreateWithData(nil, der as CFData) {
                certs.append(cert)
            }
            remainder = remainder[end.upperBound...]
        }
        return certs
    }
}
