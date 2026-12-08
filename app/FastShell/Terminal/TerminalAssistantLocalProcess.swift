import Darwin
import Foundation
import os

/// Noninteractive auxiliary invocation, never the user's active PTY. It inherits neither
/// the app's environment nor the interactive shell's current directory and functions.
enum TerminalAssistantLocalProcess {
    enum Failure: Error { case launch, deadline, outputLimit, interrupted }
    private static let active = OSAllocatedUnfairLock(initialState: 0)
    private static let retainedPerStream = 3500

    static func run(_ command: TerminalAssistantCommand, wait: TerminalAssistantCommandWait) async throws -> TerminalCommandResult {
        try Task.checkCancellation()
        let stop = OSAllocatedUnfairLock(initialState: false)
        let worker = Task.detached(priority: .userInitiated) { try collect(command, wait: wait, stop: stop) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { stop.withLock { $0 = true } }
    }

    private static func collect(_ command: TerminalAssistantCommand, wait: TerminalAssistantCommandWait,
                                stop: OSAllocatedUnfairLock<Bool>) throws -> TerminalCommandResult {
        func checkStop() throws { if stop.withLock({ $0 }) { throw CancellationError() } }
        try checkStop()
        guard active.withLock({ count in
            guard count < 3 else { return false }
            count += 1
            return true
        }) else { throw Failure.launch }
        defer { active.withLock { $0 -= 1 } }

        let process = Process()
        let pipes = [Pipe(), Pipe()]
        let home = FileManager.default.homeDirectoryForCurrentUser
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command.argv
        process.currentDirectoryURL = home
        process.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                               "HOME": home.path, "LANG": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipes[0]
        process.standardError = pipes[1]
        let readers = pipes.map(\.fileHandleForReading)
        let writers = pipes.map(\.fileHandleForWriting)
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
            for file in readers + writers { try? file.close() }
        }
        guard (readers + writers).allSatisfy({ fcntl($0.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 }),
              readers.allSatisfy({ fcntl($0.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 }) else { throw Failure.launch }
        try checkStop()
        let deadline = ContinuousClock.now + wait.duration
        do { try process.run() }
        catch { throw Failure.launch }
        for writer in writers { try? writer.close() }

        var fds = readers.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var collected = [[UInt8](), [UInt8]()]
        var limited = [false, false]
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 4096)
        while fds.contains(where: { $0.fd >= 0 }) || process.isRunning {
            try checkStop()
            guard ContinuousClock.now < deadline else { throw Failure.deadline }
            if poll(&fds, nfds_t(fds.count), 40) < 0 {
                if errno == EINTR { continue }
                throw Failure.interrupted
            }
            for i in fds.indices where fds[i].revents != 0 {
                let count = read(fds[i].fd, &buffer, buffer.count)
                if count > 0 {
                    total += count
                    guard total <= 512 * 1024 else { throw Failure.outputLimit }
                    let kept = min(count, retainedPerStream - collected[i].count)
                    collected[i].append(contentsOf: buffer.prefix(kept))
                    limited[i] = limited[i] || kept < count
                } else if count == 0 { fds[i].fd = -1 }
                else if errno != EINTR && errno != EAGAIN { throw Failure.interrupted }
            }
        }
        try checkStop()
        guard process.terminationReason == .exit else { throw Failure.interrupted }
        return TerminalCommandResult(exitStatus: UInt32(bitPattern: process.terminationStatus),
                                     stdout: collected[0], stderr: collected[1],
                                     stdoutLimited: limited[0], stderrLimited: limited[1])
    }
}
