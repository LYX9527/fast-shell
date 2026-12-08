package fastshell.jdbc;

import java.util.concurrent.atomic.AtomicLong;

import static fastshell.jdbc.Protocol.ERROR_BUSY;
import static fastshell.jdbc.Protocol.Rejected;

/** Shared allowance for catalog listings and editable grid snapshots retained across requests. */
final class RetainedMemory {
    private static final long LIMIT = 32L * 1024 * 1024;
    private final AtomicLong used = new AtomicLong();

    void replace(long previous, long replacement) throws Rejected {
        long delta = replacement - previous;
        if (delta <= 0) {
            used.addAndGet(delta);
            return;
        }
        long current;
        do {
            current = used.get();
            if (delta > LIMIT - current) throw new Rejected(ERROR_BUSY);
        } while (!used.compareAndSet(current, current + delta));
    }

    void release(long amount) { used.addAndGet(-amount); }
}
