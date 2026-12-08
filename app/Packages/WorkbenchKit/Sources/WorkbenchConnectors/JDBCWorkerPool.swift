import Darwin
import Foundation
import os

/// The launch paths select the driver and runtime; filesystem identities also distinguish an
/// installation replaced at the same path. No per-connection credentials belong in this key.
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

    let launch: JDBCLaunch
    private let artifacts: [Artifact?]

    init(_ launch: JDBCLaunch) {
        self.launch = launch
        artifacts = ([launch.java.path] + launch.classpath.split(separator: ":").map(String.init)).map(Artifact.init)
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
        let key = JDBCWorkerKey(launch)
        return try entries.withLock { entries in
            var entry: Entry
            if let existing = entries[key], existing.worker.isRunning {
                entry = existing
            } else {
                entry = Entry(worker: try JDBCWorkerProcess(launch), leases: 0)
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
                // No session can be affected by stopping the now-unowned process.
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
