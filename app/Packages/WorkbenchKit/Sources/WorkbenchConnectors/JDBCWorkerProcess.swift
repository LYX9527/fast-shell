import Darwin
import Dispatch
import Foundation
import os

/// One native SQL plugin process. The reader only routes replies, the writer only emits complete frames,
/// and callers wait on their own request, never on a different database session.
final class JDBCWorkerProcess: @unchecked Sendable {
    enum Admission: Error { case busy }

    private static let version: UInt8 = 3
    private static let headerBytes = 10
    private static let maximumQueuedBytes = 64 * 1024 * 1024
    private static let channelClosed = JDBCError(localizing: "数据库插件进程通道已关闭。")
    private static let workerExited = JDBCError(localizing: "数据库插件进程已退出。")

    private struct State: Sendable {
        var running = true
        var nextSession: UInt32 = 0
        var nextRequest: UInt32 = 0
        var queuedBytes = 0
        var requests: [UInt32: Reply] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let writer = DispatchQueue(label: "com.fastshell.workbench.sql-plugin-writer", qos: .userInitiated)
    private let process = Process()
    private let pipes = (input: Pipe(), output: Pipe())

    init(executable: URL, engine: JDBCEngine) throws {
        let scratch = try JDBCScratch()
        let input = pipes.input.fileHandleForWriting
        guard fcntl(input.fileDescriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw JDBCError(localizing: "无法建立数据库插件进程通道。")
        }
        process.executableURL = executable
        process.arguments = [engine.rawValue]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": scratch.url.path, "TMPDIR": scratch.url.path]
        process.currentDirectoryURL = scratch.url
        process.standardInput = pipes.input
        process.standardOutput = pipes.output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [scratch] _ in withExtendedLifetime(scratch) {} }
        do { try process.run() }
        catch { throw JDBCError(localizing: "无法启动已安装的数据库插件。") }

        let output = pipes.output.fileHandleForReading
        Thread.detachNewThread { [weak self, output] in
            let fd = output.fileDescriptor
            do {
                while let prefix = try Self.readBytes(4, from: fd) {
                    let size = Int(prefix.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self)) })
                    guard (Self.headerBytes...JDBCGridLimits.replyBytes).contains(size),
                          let frame = try Self.readBytes(size, from: fd) else { throw JDBCWire.invalid }
                    guard let worker = self else { return }
                    try worker.receive(frame)
                }
                self?.stop(reason: Self.workerExited)
            } catch {
                self?.stop(reason: error as? JDBCError ?? Self.channelClosed)
            }
        }
    }

    var isRunning: Bool { state.withLock { $0.running } }

    func makeSessionID() throws -> UInt32 {
        try state.withLock {
            guard $0.running, $0.nextSession < UInt32.max else { throw Self.channelClosed }
            $0.nextSession += 1
            return $0.nextSession
        }
    }

    func closeSession(_ session: UInt32) {
        let frame = Self.frame(request: 0, session: session, operation: 6, body: Data())
        enqueue(frame)
    }

    func cancelRequest(_ request: UInt32, session: UInt32) {
        var payload = JDBCWire()
        payload.integer(request)
        let frame = Self.frame(request: 0, session: session, operation: 22, body: payload.data)
        enqueue(frame)
    }

    func exchange(session: UInt32, operation: UInt8, payload: Data, seconds: Double, replyLimit: Int,
                  nonDestructiveCancel: Bool = false) throws -> JDBCWire {
        try Task.checkCancellation()
        let reply = Reply(session: session, limit: replyLimit)
        let bytes = 4 + Self.headerBytes + payload.count
        let request = try state.withLock {
            guard $0.running, $0.nextRequest < UInt32.max else { throw Self.channelClosed }
            guard bytes <= Self.maximumQueuedBytes - $0.queuedBytes else { throw Admission.busy }
            $0.queuedBytes += bytes
            $0.nextRequest += 1
            $0.requests[$0.nextRequest] = reply
            return $0.nextRequest
        }
        defer { _ = state.withLock { $0.requests.removeValue(forKey: request) } }
        let deadline = DispatchTime.now() + seconds
        enqueue(Self.frame(request: request, session: session, operation: operation, body: payload), request: request, reserved: bytes)
        do {
            return try reply.wait(until: deadline)
        } catch is CancellationError where nonDestructiveCancel {
            cancelRequest(request, session: session)
            // Drain the cancelled reply briefly so the session lane remains ordered and reusable.
            _ = try? reply.waitIgnoringTaskCancellation(until: DispatchTime.now() + .milliseconds(400))
            throw CancellationError()
        }
    }

    func stop(reason: JDBCError = JDBCError(localizing: "数据库插件进程已退出。")) {
        let pending = state.withLock { state -> [Reply]? in
            guard state.running else { return nil }
            state.running = false
            let pending = Array(state.requests.values)
            state.requests.removeAll()
            return pending
        }
        guard let pending else { return }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        for waiter in pending { waiter.complete(.failure(reason)) }
    }

    private static func frame(request: UInt32, session: UInt32, operation: UInt8, body: Data) -> Data {
        var output = JDBCWire()
        output.integer(UInt32(body.count + headerBytes))
        output.integer(version)
        output.integer(request)
        output.integer(session)
        output.integer(operation)
        output.data.append(body)
        return output.data
    }

    private func receive(_ frame: Data) throws {
        var wire = JDBCWire(data: frame)
        guard try wire.integer() as UInt8 == Self.version else { throw JDBCWire.invalid }
        let request: UInt32 = try wire.integer(), session: UInt32 = try wire.integer()
        let reply = try state.withLock { state -> Reply? in
            guard state.running else { return nil }
            guard request != 0, request <= state.nextRequest, session != 0 else { throw JDBCWire.invalid }
            if let pending = state.requests[request] {
                guard pending.session == session, frame.count <= pending.limit else { throw JDBCWire.invalid }
                return pending
            }
            return nil
        }
        reply?.complete(.success(wire))
    }

    private func enqueue(_ data: Data, request: UInt32? = nil, reserved: Int = 0) {
        writer.async { [weak self] in
            guard let self else { return }
            defer { self.state.withLock { $0.queuedBytes -= reserved } }
            guard self.state.withLock({ state in
                state.running && (request.map { state.requests[$0] != nil } ?? true)
            }) else { return }
            do { try self.writeFrame(data) }
            catch { self.stop(reason: Self.channelClosed) }
        }
    }

    private func writeFrame(_ data: Data) throws {
        let fd = pipes.input.fileHandleForWriting.fileDescriptor
        let deadline = DispatchTime.now() + .seconds(5)
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Void in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                guard DispatchTime.now() < deadline else { throw Self.channelClosed }
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&descriptor, 1, 50)
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw Self.channelClosed
                }
                if ready == 0 { continue }
                let n = write(fd, base.advanced(by: offset), bytes.count - offset)
                if n > 0 { offset += n }
                else if n == 0 || (errno != EAGAIN && errno != EINTR) { throw Self.channelClosed }
            }
        }
    }

    private static func readBytes(_ count: Int, from fd: Int32) throws -> Data? {
        var bytes = Data(count: count)
        let complete = try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < count {
                let n = read(fd, base.advanced(by: offset), count - offset)
                if n > 0 { offset += n }
                else if n == 0 {
                    if offset == 0 { return false }
                    throw JDBCWire.invalid
                } else if errno != EINTR { throw channelClosed }
            }
            return true
        }
        return complete ? bytes : nil
    }

    private final class Reply: Sendable {
        let session: UInt32
        let limit: Int
        private let ready = DispatchSemaphore(value: 0)
        private let result = OSAllocatedUnfairLock<Result<JDBCWire, JDBCError>?>(initialState: nil)

        init(session: UInt32, limit: Int) { (self.session, self.limit) = (session, limit) }

        func complete(_ value: Result<JDBCWire, JDBCError>) {
            let first = result.withLock { result in
                guard result == nil else { return false }
                result = value
                return true
            }
            if first { ready.signal() }
        }

        func wait(until deadline: DispatchTime) throws -> JDBCWire {
            while true {
                try Task.checkCancellation()
                let now = DispatchTime.now()
                guard now < deadline else { throw JDBCError(localizing: "数据库插件进程超时，连接已关闭。") }
                if ready.wait(timeout: min(now + .milliseconds(35), deadline)) == .success {
                    try Task.checkCancellation()
                    guard let reply = result.withLock({ $0 }) else { throw JDBCWire.invalid }
                    return try reply.get()
                }
            }
        }

        func waitIgnoringTaskCancellation(until deadline: DispatchTime) throws -> JDBCWire {
            let now = DispatchTime.now()
            guard now < deadline, ready.wait(timeout: deadline) == .success,
                  let reply = result.withLock({ $0 }) else { throw Self.timedOut }
            return try reply.get()
        }

        private static let timedOut = JDBCError(localizing: "数据库操作取消超时。")
    }
}
