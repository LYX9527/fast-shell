import Dispatch
import FastShellCore
import Foundation

struct CoreEvent: Sendable {
    let session: UInt64
    let kind: Int32
    let value: Int32
    let signal: Int32
    let hop: Int
    let bytes: [UInt8]
    let transferProgress: SSHTransferProgress?

    init?(copying item: FS_Event, remainingBytes: Int) {
        guard item.session != 0 else { return nil }
        var progress: SSHTransferProgress?
        switch item.kind {
        case FS_EVENT_OUTPUT:
            guard let data = item.bytes, item.length > 0, item.length <= remainingBytes else { return nil }
            bytes = Array(UnsafeBufferPointer(start: data, count: item.length))
        case FS_EVENT_SSH_CHALLENGE:
            guard item.value > 0, (0...3).contains(item.hop) else { return nil }
            switch item.signal {
            case FS_SSH_HOST_KEY, FS_SSH_KEYBOARD_INTERACTIVE:
                let limit = item.signal == FS_SSH_HOST_KEY ? 1024 : Int(FS_SSH_MAX_AUTH_PAYLOAD_BYTES)
                guard let data = item.bytes, item.length > 0, item.length <= min(limit, remainingBytes) else { return nil }
                bytes = Array(UnsafeBufferPointer(start: data, count: item.length))
            case FS_SSH_PASSWORD, FS_SSH_PRIVATE_KEY, FS_SSH_AGENT:
                guard item.bytes == nil, item.length == 0 else { return nil }
                bytes = []
            default: return nil
            }
        case FS_EVENT_SSH_TOOL_RESULT:
            guard item.value > 0, (0...11).contains(item.signal), item.length <= min(32_768, remainingBytes),
                  item.signal == 0 || item.length == 0 else { return nil }
            if item.length == 0 {
                guard item.bytes == nil else { return nil }
                bytes = []
            } else {
                guard let data = item.bytes else { return nil }
                bytes = Array(UnsafeBufferPointer(start: data, count: item.length))
            }
        case FS_EVENT_SSH_TOOL_PROGRESS:
            guard item.value > 0, (0...1).contains(item.signal), let data = item.bytes,
                  item.length == 16, item.length <= remainingBytes else { return nil }
            bytes = Array(UnsafeBufferPointer(start: data, count: item.length))
            guard let decoded = SSHTransferProgress(payload: bytes, totalKnown: item.signal == 1) else { return nil }
            progress = decoded
        case FS_EVENT_STARTED, FS_EVENT_INPUT_READY, FS_EVENT_EXITED, FS_EVENT_CANCELLED, FS_EVENT_FAILED:
            guard item.bytes == nil, item.length == 0 else { return nil }
            bytes = []
        default:
            return nil
        }
        session = item.session
        kind = item.kind
        value = item.value
        signal = item.signal
        hop = Int(item.hop)
        transferProgress = progress
    }
}

struct TerminalSize: Equatable {
    var rows: UInt16
    var cols: UInt16
    var width: UInt16 = 0
    var height: UInt16 = 0

    static let initial = TerminalSize(rows: 24, cols: 80)

    var native: FS_Size {
        FS_Size(rows: rows, cols: cols, pixel_width: width, pixel_height: height)
    }
}

private final class EngineHandle: @unchecked Sendable {
    private let ptr: OpaquePointer
    private let lock = NSLock()
    private var running = true

    init?() {
        var engine: OpaquePointer?
        guard fs_engine_create(UInt32(FS_ABI_VERSION), &engine) == FS_OK, let engine else { return nil }
        ptr = engine
    }

    func call(_ action: (OpaquePointer) -> Int32) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return running ? action(ptr) : FS_CLOSED
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        running = false
        _ = fs_shutdown(ptr)
    }

    func pump(_ receive: @escaping @MainActor @Sendable ([CoreEvent]) -> Void,
              released: @escaping @MainActor @Sendable ([UInt64]) -> Void) -> Int32 {
        defer {
            stop()
            fs_engine_destroy(ptr)
        }
        let batchBudget = 32 * 1024
        while true {
            var lease: OpaquePointer?
            let status = fs_wait_batch(ptr, UInt32(batchBudget), 30_000, &lease)
            if status == FS_TIMEOUT { continue }
            guard status == FS_OK else { return status }
            guard let lease else { return FS_INTERNAL }
            guard let events = Self.copyEvents(lease, budget: batchBudget) else {
                // Do not render a partial stream if the batch cannot be decoded.
                fs_release_batch(lease)
                return FS_INTERNAL
            }
            let consumed = DispatchSemaphore(value: 0)
            DispatchQueue.main.async {
                receive(events)
                consumed.signal()
            }
            // Only the pump thread waits. Rust keeps the credit until Swift has parsed the batch.
            consumed.wait()
            fs_release_batch(lease)
            let finished = events.compactMap { event -> UInt64? in
                switch event.kind {
                case FS_EVENT_EXITED, FS_EVENT_CANCELLED, FS_EVENT_FAILED: event.session
                default: nil
                }
            }
            if !finished.isEmpty { DispatchQueue.main.async { released(finished) } }
        }
    }

    private static func copyEvents(_ batch: OpaquePointer, budget: Int) -> [CoreEvent]? {
        let count = fs_batch_count(batch)
        guard (1...32).contains(count) else { return nil }
        var remaining = budget
        var events: [CoreEvent] = []
        events.reserveCapacity(count)
        for index in 0..<count {
            var item = FS_Event()
            guard fs_batch_at(batch, index, &item) == FS_OK,
                  let event = CoreEvent(copying: item, remainingBytes: remaining) else { return nil }
            events.append(event)
            remaining -= event.bytes.count
        }
        return events
    }
}

@MainActor
final class CoreBridge {
    private let handle: EngineHandle

    init?(
        receive: @escaping @MainActor @Sendable ([CoreEvent]) -> Void,
        didStop: @escaping @MainActor @Sendable (Int32) -> Void,
        released: @escaping @MainActor @Sendable ([UInt64]) -> Void = { _ in }
    ) {
        guard let handle = EngineHandle() else { return nil }
        self.handle = handle
        Thread.detachNewThread {
            Thread.current.name = "FastShell events"
            let status = handle.pump(receive, released: released)
            DispatchQueue.main.async { didStop(status) }
        }
    }

    deinit { handle.stop() }

    func open(_ size: TerminalSize, shell: String? = nil) -> (status: Int32, session: UInt64) {
        var id: UInt64 = 0
        let status: Int32
        if let shell {
            status = Array(shell.utf8).withUnsafeBufferPointer { path in
                handle.call { fs_open_local_with_shell($0, size.native, path.baseAddress, path.count, &id) }
            }
        } else {
            status = handle.call { fs_open_local($0, size.native, &id) }
        }
        return (status, id)
    }

    static var sshAvailable: Bool { fs_ssh_available() != 0 }

    func openSSH(host: String, port: UInt16, user: String, size: TerminalSize) -> (status: Int32, session: UInt64) {
        var id: UInt64 = 0
        let status = Array(host.utf8).withUnsafeBufferPointer { hostBytes in
            Array(user.utf8).withUnsafeBufferPointer { userBytes in
                handle.call { fs_open_ssh($0, size.native, hostBytes.baseAddress, hostBytes.count,
                                          port, userBytes.baseAddress, userBytes.count, &id) }
            }
        }
        return (status, id)
    }

    func openSSH(route: [ConnectionProfile], size: TerminalSize,
                 proxyURL: String? = nil, agentForwarding: Bool = false) -> (status: Int32, session: UInt64) {
        var id: UInt64 = 0
        let trimmedProxy = proxyURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedProxy.isEmpty && !agentForwarding {
            let status = Self.sshRouteWire(route).withUnsafeBufferPointer { data in
                handle.call { fs_open_ssh_route($0, size.native, data.baseAddress, data.count, &id) }
            }
            return (status, id)
        }
        let status = Self.sshRouteWire(route).withUnsafeBufferPointer { data in
            Array(trimmedProxy.utf8).withUnsafeBufferPointer { proxyBytes in
                handle.call {
                    fs_open_ssh_route_ex(
                        $0,
                        size.native,
                        data.baseAddress,
                        data.count,
                        trimmedProxy.isEmpty ? nil : proxyBytes.baseAddress,
                        trimmedProxy.isEmpty ? 0 : proxyBytes.count,
                        agentForwarding ? 1 : 0,
                        &id
                    )
                }
            }
        }
        return (status, id)
    }

    func openMosh(route: [ConnectionProfile], bundledClient: URL, size: TerminalSize) -> (status: Int32, session: UInt64) {
        var id: UInt64 = 0
        let status = Self.sshRouteWire(route).withUnsafeBufferPointer { data in
            Array(bundledClient.path.utf8).withUnsafeBufferPointer { client in
                handle.call { fs_open_mosh_route($0, size.native, data.baseAddress, data.count,
                                                 client.baseAddress, client.count, &id) }
            }
        }
        return (status, id)
    }

    private static func sshRouteWire(_ route: [ConnectionProfile]) -> [UInt8] {
        let wire = route.map { hop in
            let endpoint = "\(hop.host)\t\(hop.port)\t\(hop.user)"
            switch hop.authentication {
            case .password: return endpoint
            case .key: return endpoint + "\tkey"
            case .interactive: return endpoint + "\tinteractive"
            case .agent: return endpoint + "\tagent"
            }
        }.joined(separator: "\n")
        return Array(wire.utf8)
    }

    func openDocker(_ parent: UInt64, container: String, socket: String, interactive: Bool,
                    size: TerminalSize = .initial) -> (status: Int32, session: UInt64) {
        var id: UInt64 = 0
        let status = Array(container.utf8).withUnsafeBufferPointer { container in
            Array(socket.utf8).withUnsafeBufferPointer { socket in
                handle.call { fs_open_docker($0, parent, size.native, interactive ? 1 : 0,
                                             container.baseAddress, container.count, socket.baseAddress, socket.count, &id) }
            }
        }
        return (status, id)
    }

    func sshTool(_ session: UInt64, id: Int32, operation: Int32, path: String, other: String, fd: Int32) -> Int32 {
        Array(path.utf8).withUnsafeBufferPointer { path in
            Array(other.utf8).withUnsafeBufferPointer { other in
                handle.call { fs_ssh_tool($0, session, id, operation, path.baseAddress, path.count, other.baseAddress, other.count, fd) }
            }
        }
    }

    func cancelSSHTool(_ session: UInt64, id: Int32) { _ = handle.call { fs_cancel_ssh_tool($0, session, id) } }

    func startForward(_ session: UInt64, id: Int32, ipv6: Bool, localPort: UInt16, host: String, remotePort: UInt16)
        -> (status: Int32, port: UInt16) {
        var bound: UInt16 = 0
        let status = Array(host.utf8).withUnsafeBufferPointer { bytes in
            handle.call { fs_start_forward($0, session, id, ipv6 ? 1 : 0, localPort,
                                          bytes.baseAddress, bytes.count, remotePort, &bound) }
        }
        return (status, bound)
    }

    func startDynamicForward(_ session: UInt64, id: Int32, ipv6: Bool, port: UInt16) -> (status: Int32, port: UInt16) {
        var bound: UInt16 = 0
        let status = handle.call { fs_start_dynamic_forward($0, session, id, ipv6 ? 1 : 0, port, &bound) }
        return (status, bound)
    }

    func startRemoteForward(_ session: UInt64, id: Int32, ipv6: Bool, port: UInt16, target: UInt16) -> Int32 {
        handle.call { fs_start_remote_forward($0, session, id, ipv6 ? 1 : 0, port, target) }
    }

    func stopForward(_ session: UInt64, id: Int32) -> Int32 {
        handle.call { fs_stop_forward($0, session, id) }
    }

    func forwardStatus(_ session: UInt64, id: Int32) -> (status: Int32, info: FS_ForwardStatus, port: UInt16) {
        var info = FS_ForwardStatus()
        var port: UInt16 = 0
        let status = handle.call { fs_forward_status_with_port($0, session, id, &info, &port) }
        return (status, info, port)
    }

    func approveHost(_ session: UInt64, _ challenge: Int32) -> Int32 {
        handle.call { fs_ssh_approve_host($0, session, challenge) }
    }

    func submitPassword(_ password: String, session: UInt64, challenge: Int32) -> Int32 {
        var secret = Array(password.utf8)
        defer { _ = secret.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in raw.initializeMemory(as: UInt8.self, repeating: 0) } }
        return secret.withUnsafeBufferPointer { data in
            handle.call { fs_ssh_password($0, session, challenge, data.baseAddress, data.count) }
        }
    }

    func submitKeyboardResponses(_ responses: [String], session: UInt64, challenge: Int32) -> Int32 {
        var wire: [UInt8] = []
        defer { _ = wire.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in raw.initializeMemory(as: UInt8.self, repeating: 0) } }
        for response in responses {
            let length = response.utf8.count
            guard length <= 4096, wire.count + 2 + length <= Int(FS_SSH_MAX_AUTH_PAYLOAD_BYTES) else { return FS_INVALID }
            wire.append(UInt8(length >> 8))
            wire.append(UInt8(truncatingIfNeeded: length))
            wire.append(contentsOf: response.utf8)
        }
        return wire.withUnsafeBufferPointer { data in
            handle.call { fs_ssh_keyboard_response($0, session, challenge, data.baseAddress, data.count) }
        }
    }

    func submitAgentSocket(_ path: String?, session: UInt64, challenge: Int32) -> Int32 {
        Array((path ?? "").utf8).withUnsafeBufferPointer { data in
            handle.call { fs_ssh_agent($0, session, challenge, data.baseAddress, data.count) }
        }
    }

    nonisolated static func validatePrivateKey(_ key: Data, passphrase: Data) throws {
        let status = withKeyBytes(key, passphrase) { fs_ssh_validate_private_key($0, $1, $2, $3) }
        guard status == FS_OK else { throw KeyValidationError(status) }
    }

    private struct KeyValidationError: LocalizedError {
        let status: Int32
        init(_ status: Int32) { self.status = status }
        var errorDescription: String? {
            switch status {
            case FS_KEY_PASSPHRASE_REQUIRED: WorkbenchLocalization.string("此私钥已加密，请输入私钥口令。")
            case FS_KEY_DECRYPT_FAILED: WorkbenchLocalization.string("无法解锁私钥，请核对口令和文件。")
            case FS_KEY_UNSUPPORTED: WorkbenchLocalization.string("不支持此私钥。请选择 OpenSSH 格式的 Ed25519、ECDSA 或 RSA 私钥。")
            case FS_UNAVAILABLE: WorkbenchLocalization.string("此构建未启用 SSH，无法验证私钥。")
            default: WorkbenchLocalization.string("不是有效的私钥。请选择私钥文件，而不是 .pub 公钥。")
            }
        }
    }

    func submitPrivateKey(_ key: Data, passphrase: Data, session: UInt64, challenge: Int32) -> Int32 {
        Self.withKeyBytes(key, passphrase) { key, size, phrase, phraseSize in
            handle.call { fs_ssh_private_key($0, session, challenge, key, size, phrase, phraseSize) }
        }
    }

    nonisolated private static func withKeyBytes<T>(_ key: Data, _ passphrase: Data,
                                                   _ body: (UnsafePointer<UInt8>?, Int, UnsafePointer<UInt8>?, Int) -> T) -> T {
        key.withUnsafeBytes { (keyBytes: UnsafeRawBufferPointer) in
            passphrase.withUnsafeBytes { (phraseBytes: UnsafeRawBufferPointer) in
                body(keyBytes.bindMemory(to: UInt8.self).baseAddress, keyBytes.count,
                     phraseBytes.isEmpty ? nil : phraseBytes.bindMemory(to: UInt8.self).baseAddress, phraseBytes.count)
            }
        }
    }

    func write(_ session: UInt64, _ bytes: [UInt8]) -> Int32 {
        bytes.withUnsafeBufferPointer { data in
            handle.call { fs_write($0, session, data.baseAddress, data.count) }
        }
    }

    func resize(_ session: UInt64, _ size: TerminalSize) {
        _ = handle.call { fs_resize($0, session, size.native) }
    }

    func close(_ session: UInt64) {
        _ = handle.call { fs_close($0, session) }
    }

    func shutdown() { handle.stop() }
}
