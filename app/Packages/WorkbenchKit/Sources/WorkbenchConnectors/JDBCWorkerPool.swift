import Darwin
import Foundation
import os

private struct JDBCWorkerKey: Hashable, Sendable {
    private struct Artifact: Hashable, Sendable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    let executable: URL
    let engine: JDBCEngine
    private let artifact: Artifact?

    init(executable: URL, engine: JDBCEngine) {
        self.executable = executable
        self.engine = engine
        self.artifact = Artifact(executable.path)
    }
}

/// Shared across connectors and windows. Leases own protocol lanes, not connections from a reuse pool.
final class JDBCWorkerPool: Sendable {
    static let shared = JDBCWorkerPool()

    private struct Entry: Sendable {
        let worker: JDBCWorkerProcess
        var leases: Int
    }

    private let entries = OSAllocatedUnfairLock(initialState: [JDBCWorkerKey: Entry]())

    func acquire(_ launch: JDBCLaunch) throws -> Lease {
        guard case let .plugin(executable) = launch.mode else {
            throw JDBCError(localizing: "内置数据库引擎不使用外部插件进程。")
        }
        let key = JDBCWorkerKey(executable: executable, engine: launch.engine)
        return try entries.withLock { entries in
            var entry: Entry
            if let existing = entries[key], existing.worker.isRunning {
                entry = existing
            } else {
                entry = Entry(worker: try JDBCWorkerProcess(executable: executable, engine: launch.engine), leases: 0)
            }
            let id = try entry.worker.makeSessionID()
            entry.leases += 1
            entries[key] = entry
            return Lease(worker: entry.worker, id: id, key: key, pool: self)
        }
    }

    fileprivate func release(_ key: JDBCWorkerKey, worker: JDBCWorkerProcess, session: UInt32) {
        entries.withLock { entries in
            guard var entry = entries[key], entry.worker === worker else { return }
            entry.leases -= 1
            if entry.leases == 0 {
                worker.stop()
                entries.removeValue(forKey: key)
            } else {
                worker.closeSession(session)
                entries[key] = entry
            }
        }
    }

    final class Lease: Sendable {
        let worker: JDBCWorkerProcess
        let id: UInt32
        private let key: JDBCWorkerKey
        private let pool: JDBCWorkerPool

        fileprivate init(worker: JDBCWorkerProcess, id: UInt32, key: JDBCWorkerKey, pool: JDBCWorkerPool) {
            (self.worker, self.id, self.key, self.pool) = (worker, id, key, pool)
        }

        deinit { pool.release(key, worker: worker, session: id) }
    }
}
