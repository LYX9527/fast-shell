package fastshell.jdbc;

import java.util.*;
import java.util.concurrent.TimeUnit;

import fastshell.jdbc.Rows.Cell;

/** Bounded browse snapshots, each scoped to a non-reusable connection-local ID. */
final class Snapshots {
    private static final int SNAPSHOT_MAX = 4;
    static final long SNAPSHOT_TTL = TimeUnit.MINUTES.toNanos(5);

    record Snapshot(TableShape shape, List<List<Cell>> rows, List<BitSet> eligible, BitSet deletable,
                            List<String> deleteTokens, long createdAt) {}

    private final Map<Integer, Snapshot> snapshots = new LinkedHashMap<>();
    private int nextSnapshot = 1;

    void clear() { snapshots.clear(); }
    Snapshot get(int id) { return snapshots.get(id); }
    void remove(int id) { snapshots.remove(id); }

    int cache(TableShape shape, List<List<Cell>> rows, List<BitSet> eligible, BitSet deletable, List<String> deleteTokens) {
        long now = System.nanoTime();
        snapshots.values().removeIf(snapshot -> now - snapshot.createdAt > SNAPSHOT_TTL);
        if (snapshots.size() == SNAPSHOT_MAX) snapshots.remove(snapshots.keySet().iterator().next());
        if (nextSnapshot <= 0) return 0; // Never reuse a snapshot ID on this connection.
        int id = nextSnapshot++;
        snapshots.put(id, new Snapshot(shape, rows, eligible, deletable, deleteTokens, now));
        return id;
    }
}
