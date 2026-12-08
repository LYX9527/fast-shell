package fastshell.jdbc;

import java.util.*;
import java.util.concurrent.TimeUnit;

import fastshell.jdbc.Protocol.Rejected;
import fastshell.jdbc.Rows.Cell;

/** Bounded browse snapshots, each scoped to a non-reusable connection-local ID. */
final class Snapshots {
    private static final int SNAPSHOT_MAX = 4;
    static final long SNAPSHOT_TTL = TimeUnit.MINUTES.toNanos(5);

    record Snapshot(TableShape shape, List<List<Cell>> rows, List<BitSet> eligible, BitSet deletable,
                            List<String> deleteTokens, long createdAt, long retainedBytes) {}

    private final RetainedMemory memory;
    private final Map<Integer, Snapshot> snapshots = new LinkedHashMap<>();
    private int nextSnapshot = 1;

    Snapshots(RetainedMemory memory) { this.memory = memory; }

    void clear() {
        memory.release(snapshots.values().stream().mapToLong(Snapshot::retainedBytes).sum());
        snapshots.clear();
    }

    Snapshot get(int id) { return snapshots.get(id); }

    void remove(int id) {
        var removed = snapshots.remove(id);
        if (removed != null) memory.release(removed.retainedBytes());
    }

    int cache(TableShape shape, List<List<Cell>> rows, List<BitSet> eligible, BitSet deletable, List<String> deleteTokens)
            throws Rejected {
        long now = System.nanoTime();
        for (var entries = snapshots.values().iterator(); entries.hasNext(); ) {
            var old = entries.next();
            if (now - old.createdAt() > SNAPSHOT_TTL) {
                entries.remove();
                memory.release(old.retainedBytes());
            }
        }
        if (nextSnapshot <= 0) return 0; // Never reuse a snapshot ID on this connection.
        Integer oldest = snapshots.size() == SNAPSHOT_MAX ? snapshots.keySet().iterator().next() : null;
        long bytes = 4096 + 128L * rows.size();
        for (var row : rows) for (var cell : row) bytes += 72 + 2L * cell.value().length();
        if (deleteTokens != null) {
            for (var token : deleteTokens) if (token != null) bytes += 48 + 2L * token.length();
        }
        memory.replace(oldest == null ? 0 : snapshots.get(oldest).retainedBytes(), bytes);
        if (oldest != null) snapshots.remove(oldest);
        int id = nextSnapshot++;
        snapshots.put(id, new Snapshot(shape, rows, eligible, deletable, deleteTokens, now, bytes));
        return id;
    }
}
